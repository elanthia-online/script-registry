# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "uri"
require "yaml"
require "zlib"

module Registry
  # Builds index.json from registry.yaml (lich-5#1678 §5.2).
  #
  # For each source: use its published manifest when it has one (community-scripts
  # publishes index.json; EO's curated repos publish a jinx manifest.json),
  # otherwise list the git tree through the GitHub API and read each script's
  # header. Every entry is pinned to the commit SHA the source was indexed at,
  # so a raw-download URL in the index can't change under a client until the
  # next build, and the index records exactly what was published.
  #
  # Every entry gets a sha256 of the bytes behind its url, so ;repository
  # checks one field whatever the source. Sources that don't publish one
  # (a jinx manifest, a tree walk) have their files downloaded at the pinned
  # commit and hashed; the previous index is a cache keyed by git blob, so
  # only files that changed are downloaded again.
  module Aggregate
    USER_AGENT = "script-registry-aggregator"
    HEADER_FIELD = ->(key) { /^[\s\t#]*#{key}\s*:[ \t]*(.*?)[ \t]*$/i }
    TRUST = %w[curated community external].freeze
    GAMES = %w[gs dr].freeze
    GAME_NAMES = { "gs" => "gs", "gs4" => "gs", "gsiv" => "gs", "gemstone" => "gs", "gemstone iv" => "gs",
                   "dr" => "dr", "dragonrealms" => "dr", "any" => "any", "all" => "any" }.freeze
    MAX_REDIRECTS = 5
    # Cached entries are reused only when they were derived by this exact
    # aggregator: any edit to this file (header parsing, GAME_NAMES, what an
    # entry holds) changes RULES and costs one full rehash, with no version to
    # remember to bump.
    RULES = Digest::SHA256.file(__FILE__).hexdigest

    Source = Struct.new(:id, :repo, :branch, :path, :game, :trust, :manifest, :games, :cross_game, :maintainers, keyword_init: true)

    class << self
      # @param registry [Hash] parsed registry.yaml
      # @param fetch [#call] fetch.(url, token) -> String body, injectable for tests
      # @param previous [Hash, nil] the last published index, used as a cache
      # @return [Hash] the index
      def build(registry, fetch: method(:http_get), now: Time.now.to_i, token: ENV["GITHUB_TOKEN"], previous: nil)
        sources = registry.fetch("sources").map { |s| Source.new(**s.transform_keys(&:to_sym)) }
        sources.each { |s| raise ArgumentError, "#{s.id}: trust must be one of #{TRUST.join(', ')}" unless TRUST.include?(s.trust) }
        entries = []
        source_meta = []
        sources.each do |s|
          sha = head_sha(s, fetch, token)
          cache = cache_for(s, previous)
          list = s.manifest ? from_manifest(s, sha, fetch, token, cache) : from_tree(s, sha, fetch, token, cache)
          entries.concat(list)
          source_meta << { "id" => s.id, "repo" => s.repo, "branch" => s.branch, "trust" => s.trust, "commit" => sha,
                           "scripts" => list.size, "maintainers" => s.maintainers, "fingerprint" => fingerprint(s) }.compact
        end
        { "generated" => now, "sources" => source_meta, "collisions" => collisions(entries), "scripts" => entries }
      end

      # Names that more than one source offers to the same game. An `any`
      # script is offered to both games, so it collides with a gs or a dr
      # script of the same name. Names compare case-insensitively (Windows and
      # macOS can't hold both). One record per game; when both games see the
      # same sources, one record with game "any". Reported in the run summary;
      # ;repository installs the first (highest-trust) source and says the
      # others exist.
      def collisions(entries)
        entries.group_by { |e| e["name"].downcase }.flat_map do |name, list|
          per_game = GAMES.to_h { |g| [g, list.select { |e| [g, "any"].include?(e["game"]) }.map { |e| e["source"] }.uniq] }
                          .select { |_, srcs| srcs.size > 1 }
          if per_game.size == GAMES.size && per_game.values.uniq.size == 1
            [{ "name" => name, "game" => "any", "sources" => per_game.values.first }]
          else
            per_game.map { |g, srcs| { "name" => name, "game" => g, "sources" => srcs } }
          end
        end
      end

      # The game a script is listed for: `any` when the source names it in
      # cross_game (the core scripts every Lich install runs), else its header's
      # game, else the source's.
      def game_for(s, name, header_game)
        return "any" if Array(s.cross_game).include?(name)

        header_game || s.game || "any"
      end

      # What decides whether a cached entry still describes a file: the
      # source's settings and the aggregator's own code (RULES).
      def fingerprint(s, rules: RULES)
        Digest::SHA256.hexdigest(JSON.generate([rules, s.to_h.sort]))[0, 16]
      end

      # Entries from the previous index for this source, by [path, blob], when
      # they were derived under the same rules.
      def cache_for(s, previous, rules: RULES)
        return {} unless previous.is_a?(Hash)

        meta = Array(previous["sources"]).find { |m| m["id"] == s.id }
        return {} unless meta && meta["fingerprint"] == fingerprint(s, rules: rules)

        Array(previous["scripts"]).select { |e| e["source"] == s.id && e["blob"] && e["sha256"] }.to_h { |e| [[e["path"], e["blob"]], e] }
      end

      def head_sha(s, fetch, token)
        JSON.parse(fetch.call("https://api.github.com/repos/#{s.repo}/commits/#{s.branch}", token))["sha"]
      end

      # community-scripts index.json ({"scripts": [...]}) or a jinx manifest
      # ({"available": [...]}).
      #
      # A community-scripts index names the commit it was built from; raw URLs
      # use that commit, so each entry's sha256 matches the bytes behind its URL
      # even when the source branch has moved on since. Paths come from the
      # source's own site, so each must stay inside the directories registry.yaml
      # gives that source.
      #
      # A source that names a manifest must serve a usable one. If it can't be
      # fetched or parsed, or names a path outside the source, the run fails:
      # quietly walking the tree instead would publish entries without the
      # manifest's sha256 and owners and still look like a good build.
      def from_manifest(s, sha, fetch, token, cache)
        data = begin
          JSON.parse(fetch.call(s.manifest, nil))
        rescue StandardError => e
          raise "#{s.id}: manifest #{s.manifest} unusable: #{e.message[0, 200]}"
        end
        if data["scripts"]
          sha = data["commit"] if data["commit"].is_a?(String) && data["commit"].match?(/\A\h{40}\z/)
          list = data["scripts"].map do |e|
            raise "#{s.id}: #{e['path'].inspect} is outside the source's directories" unless allowed_path?(s, e["path"])

            entry(s, sha, name: e["name"], path: e["path"], game: e["game"], version: e["version"], author: e["author"],
                           tags: e["tags"], description: e["description"], size: e["size"], sha256: e["sha256"],
                           last_commit: e["last_commit"], owners: e["owners"])
          end
          return list if list.all? { |e| e["sha256"] }

          raise "#{s.id}: manifest #{s.manifest} has entries without a sha256"
        end
        raise "#{s.id}: manifest #{s.manifest} has neither \"scripts\" nor \"available\"" unless data["available"].is_a?(Array)

        from_jinx(s, sha, data["available"], fetch, token, cache)
      end

      # A jinx manifest describes the branch when Pages last deployed, which
      # can lag the commit being indexed. Paths and bytes therefore come from
      # the tree at that commit; the manifest supplies version, author, tags
      # and last_commit. `digest` is the base64 SHA-1 of the indexed bytes,
      # the format jinx calls `md5`, so it equals the manifest's `md5` whenever
      # the manifest is current. It is computed, never copied, so a run that
      # read a lagging manifest can't leave it wrong or missing.
      def from_jinx(s, sha, available, fetch, token, cache)
        blobs = tree(s, sha, fetch, token).to_h { |t| [t["path"], t] }
        available.select { |a| a["type"] == "script" && a["file"].to_s.end_with?(".lic") }.filter_map do |a|
          file = URI.decode_www_form_component(File.basename(a["file"]))
          path = File.join(s.path.to_s, file).delete_prefix("/")
          name = file.delete_suffix(".lic")
          t = blobs[path]
          unless t
            warn "#{s.id}: #{path} is in the manifest but not at #{sha[0, 7]}; skipped"
            next
          end
          if (hit = cache[[path, t["sha"]]]) && hit["digest"]
            sha256 = hit["sha256"]
            game = hit["game"]
            digest = hit["digest"]
          else
            bytes = fetch.call(raw_url(s, sha, path), nil)
            sha256 = Digest::SHA256.hexdigest(bytes)
            game = game_for(s, name, header(bytes)[:game])
            digest = Digest::SHA1.base64digest(bytes)
          end
          entry(s, sha, name: name, path: path, game: game, version: a["version"], author: a["author"], tags: a["tags"],
                        size: t["size"], blob: t["sha"], sha256: sha256, digest: digest, last_commit: a["last_commit"])
        end
      end

      def tree(s, sha, fetch, token)
        tree = JSON.parse(fetch.call("https://api.github.com/repos/#{s.repo}/git/trees/#{sha}?recursive=1", token))
        raise "#{s.id}: tree truncated; split the source by path" if tree["truncated"]

        tree["tree"].select { |t| t["type"] == "blob" }
      end

      def raw_url(s, sha, path)
        "https://raw.githubusercontent.com/#{s.repo}/#{sha}/#{path.split('/').map { |p| URI.encode_uri_component(p) }.join('/')}"
      end

      # A .lic file directly inside one of the source's directories, with no
      # "..", "." or empty segments.
      def allowed_path?(s, path)
        return false unless path.is_a?(String) && path.end_with?(".lic")

        parts = path.split("/", -1)
        return false if parts.any? { |p| p.empty? || p == "." || p == ".." }

        dirs = s.games ? s.games.values : [s.path.to_s]
        dirs.any? { |d| d.empty? ? parts.size == 1 : path.start_with?("#{d}/") && !path.delete_prefix("#{d}/").include?("/") }
      end

      # A per-game directory decides the game; otherwise the header does
      # (game_for).
      def from_tree(s, sha, fetch, token, cache)
        dirs = s.games ? s.games.map { |g, d| [g, d] } : [[nil, s.path.to_s]]
        tree(s, sha, fetch, token).filter_map do |t|
          next unless t["path"].end_with?(".lic")

          dir_game, dir = dirs.find { |_, d| d.empty? ? !t["path"].include?("/") : (t["path"].start_with?("#{d}/") && !t["path"].delete_prefix("#{d}/").include?("/")) }
          next unless dir

          name = File.basename(t["path"], ".lic")
          if (hit = cache[[t["path"], t["sha"]]])
            meta = { version: hit["version"], author: hit["author"], tags: hit["tags"], description: hit["description"] }
            game = hit["game"]
            sha256 = hit["sha256"]
          else
            bytes = fetch.call(raw_url(s, sha, t["path"]), nil)
            meta = header(bytes)
            game = dir_game || game_for(s, name, meta[:game])
            sha256 = Digest::SHA256.hexdigest(bytes)
          end
          entry(s, sha, name: name, path: t["path"], game: game, version: meta[:version], author: meta[:author], tags: meta[:tags],
                        description: meta[:description], size: t["size"], blob: t["sha"], sha256: sha256)
        end
      end

      def entry(s, sha, **f)
        {
          "name" => f[:name], "source" => s.id, "trust" => s.trust, "game" => f[:game] || s.game || "any",
          "repo" => s.repo, "commit" => sha, "path" => f[:path],
          "url" => raw_url(s, sha, f[:path]),
          "version" => f[:version], "author" => f[:author], "tags" => f[:tags] || [], "description" => f[:description],
          "size" => f[:size], "sha256" => f[:sha256], "blob" => f[:blob], "digest" => f[:digest],
          "last_commit" => f[:last_commit], "owners" => f[:owners]
        }.compact
      end

      # The same header fields community-scripts reads (=begin block or leading # lines).
      def header(source)
        text = source.dup.force_encoding("UTF-8")
        text = source.b unless text.valid_encoding?
        block = text[/\A(?:[ \t]*(?:#[^\n]*)?\r?\n)*?=begin[ \t]*\r?\n(.*?)^=end/m, 1]
        scope = block || text.each_line.take_while { |l| l =~ /\A\s*(#|\z)/ }.join
        get = ->(k) { (m = scope.match(HEADER_FIELD.call(k))) && !m[1].strip.empty? ? m[1].strip : nil }
        game = get.call("game")&.downcase&.then { |g| GAME_NAMES[g.sub(/\(.*\)/, "").strip] }
        desc = block&.lines&.map(&:strip)&.reject { |l| l.empty? || l =~ /\A#?\s*[a-z_ ]+\s*:/i }&.first(3)&.join(" ")&.then { |d| d[0, 300] unless d.empty? }
        { author: get.call("author"), version: get.call("version"), tags: get.call("tags")&.split(",")&.map(&:strip)&.reject(&:empty?),
          game: game, description: desc&.scrub }
      end

      # Follows up to MAX_REDIRECTS https redirects (a Pages site moving to a
      # custom domain answers 301). The token only ever goes to api.github.com.
      def http_get(url, token)
        uri = URI(url)
        (MAX_REDIRECTS + 1).times do
          raise "GET #{uri}: not https" unless uri.scheme == "https"

          req = Net::HTTP::Get.new(uri)
          req["User-Agent"] = USER_AGENT
          req["Accept"] = "application/vnd.github+json" if uri.host == "api.github.com"
          req["Authorization"] = "Bearer #{token}" if token && uri.host == "api.github.com"
          res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 60) { |h| h.request(req) }
          return res.body if res.is_a?(Net::HTTPSuccess)
          raise "GET #{url}: #{res.code}" unless res.is_a?(Net::HTTPRedirection) && res["location"]

          uri = uri + res["location"]
        end
        raise "GET #{url}: more than #{MAX_REDIRECTS} redirects"
      end

      def write(index, out)
        json = JSON.generate(index)
        File.write(File.join(out, "index.json"), json)
        Zlib::GzipWriter.open(File.join(out, "index.json.gz")) { |gz| gz.write(json) }
      end
    end
  end
end
