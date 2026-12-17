# frozen_string_literal: true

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
  module Aggregate
    USER_AGENT = "script-registry-aggregator"
    HEADER_FIELD = ->(key) { /^[\s\t#]*#{key}\s*:[ \t]*(.*?)[ \t]*$/i }
    TRUST = %w[curated community external].freeze

    Source = Struct.new(:id, :repo, :branch, :path, :game, :trust, :manifest, :games, :maintainers, keyword_init: true)

    class << self
      # @param registry [Hash] parsed registry.yaml
      # @param fetch [#call] fetch.(url) -> String body, injectable for tests
      # @return [Hash] the index
      def build(registry, fetch: method(:http_get), now: Time.now.to_i, token: ENV["GITHUB_TOKEN"])
        sources = registry.fetch("sources").map { |s| Source.new(**s.transform_keys(&:to_sym)) }
        sources.each { |s| raise ArgumentError, "#{s.id}: trust must be one of #{TRUST.join(', ')}" unless TRUST.include?(s.trust) }
        entries = []
        source_meta = []
        sources.each do |s|
          sha = head_sha(s, fetch, token)
          list = s.manifest ? from_manifest_or_tree(s, sha, fetch, token) : from_tree(s, sha, fetch, token)
          entries.concat(list)
          source_meta << { "id" => s.id, "repo" => s.repo, "branch" => s.branch, "trust" => s.trust, "commit" => sha,
                           "scripts" => list.size, "maintainers" => s.maintainers }.compact
        end
        { "generated" => now, "sources" => source_meta, "collisions" => collisions(entries), "scripts" => entries }
      end

      # Names present in more than one source for the same game. Reported in
      # the run summary; ;depot installs the first (highest-trust) source and
      # tells the player the others exist.
      def collisions(entries)
        entries.group_by { |e| [e["game"], e["name"].downcase] }
               .select { |_, v| v.map { |e| e["source"] }.uniq.size > 1 }
               .map { |(game, name), v| { "name" => name, "game" => game, "sources" => v.map { |e| e["source"] } } }
      end

      def head_sha(s, fetch, token)
        JSON.parse(fetch.call("https://api.github.com/repos/#{s.repo}/commits/#{s.branch}", token))["sha"]
      end

      # A source whose manifest is unreachable (Pages not deployed yet, an
      # outage) or unusable (a path outside its directories) is still indexed
      # from its tree, with a warning in the log.
      def from_manifest_or_tree(s, sha, fetch, token)
        from_manifest(s, sha, fetch)
      rescue StandardError => e
        warn "#{s.id}: manifest #{s.manifest} unusable (#{e.message[0, 120]}); walking the tree instead"
        from_tree(s, sha, fetch, token)
      end

      # community-scripts index.json ({"scripts": [...]}) or a jinx manifest
      # ({"available": [...]}).
      #
      # A community-scripts index names the commit it was built from; raw URLs
      # use that commit, so each entry's sha256 matches the bytes behind its URL
      # even when the source branch has moved on since. Paths come from the
      # source's own site, so each must stay inside the directories registry.yaml
      # gives that source.
      def from_manifest(s, sha, fetch)
        data = JSON.parse(fetch.call(s.manifest, nil))
        if data["scripts"]
          sha = data["commit"] if data["commit"].is_a?(String) && data["commit"].match?(/\A\h{40}\z/)
          data["scripts"].map do |e|
            raise "#{s.id}: #{e['path'].inspect} is outside the source's directories" unless allowed_path?(s, e["path"])

            entry(s, sha, name: e["name"], path: e["path"], game: e["game"], version: e["version"], author: e["author"],
                           tags: e["tags"], description: e["description"], size: e["size"], sha256: e["sha256"],
                           last_commit: e["last_commit"], owners: e["owners"])
          end
        else
          data.fetch("available").select { |a| a["type"] == "script" && a["file"].end_with?(".lic") }.map do |a|
            file = URI.decode_www_form_component(File.basename(a["file"]))
            entry(s, sha, name: file.delete_suffix(".lic"), path: File.join(s.path.to_s, file).delete_prefix("/"),
                          game: s.game || "any", version: a["version"], author: a["author"], tags: a["tags"],
                          last_commit: a["last_commit"], digest: a["md5"])
          end
        end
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

      def from_tree(s, sha, fetch, token)
        tree = JSON.parse(fetch.call("https://api.github.com/repos/#{s.repo}/git/trees/#{sha}?recursive=1", token))
        raise "#{s.id}: tree truncated; split the source by path" if tree["truncated"]

        dirs = s.games ? s.games.map { |g, d| [g, d] } : [[s.game || "any", s.path.to_s]]
        tree["tree"].filter_map do |t|
          next unless t["type"] == "blob" && t["path"].end_with?(".lic")

          game, dir = dirs.find { |_, d| d.empty? ? !t["path"].include?("/") : (t["path"].start_with?("#{d}/") && !t["path"].delete_prefix("#{d}/").include?("/")) }
          next unless game

          source = fetch.call("https://raw.githubusercontent.com/#{s.repo}/#{sha}/#{t['path']}", nil)
          meta = header(source)
          entry(s, sha, name: File.basename(t["path"], ".lic"), path: t["path"], game: meta[:game] || game, version: meta[:version],
                        author: meta[:author], tags: meta[:tags], description: meta[:description], size: t["size"], blob: t["sha"])
        end
      end

      def entry(s, sha, **f)
        {
          "name" => f[:name], "source" => s.id, "trust" => s.trust, "game" => f[:game] || s.game || "any",
          "repo" => s.repo, "commit" => sha, "path" => f[:path],
          "url" => "https://raw.githubusercontent.com/#{s.repo}/#{sha}/#{f[:path]}",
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
        game = get.call("game")&.downcase&.then { |g| { "gs" => "gs", "gemstone" => "gs", "gemstone iv" => "gs", "gsiv" => "gs", "dr" => "dr", "dragonrealms" => "dr", "any" => "any" }[g.sub(/\(.*\)/, "").strip] }
        desc = block&.lines&.map(&:strip)&.reject { |l| l.empty? || l =~ /\A#?\s*[a-z_ ]+\s*:/i }&.first(3)&.join(" ")&.then { |d| d[0, 300] unless d.empty? }
        { author: get.call("author"), version: get.call("version"), tags: get.call("tags")&.split(",")&.map(&:strip)&.reject(&:empty?),
          game: game, description: desc&.scrub }
      end

      def http_get(url, token)
        uri = URI(url)
        req = Net::HTTP::Get.new(uri)
        req["User-Agent"] = USER_AGENT
        req["Accept"] = "application/vnd.github+json" if uri.host == "api.github.com"
        req["Authorization"] = "Bearer #{token}" if token && uri.host == "api.github.com"
        res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 60) { |h| h.request(req) }
        raise "GET #{url}: #{res.code}" unless res.is_a?(Net::HTTPSuccess)

        res.body
      end

      def write(index, out)
        json = JSON.generate(index)
        File.write(File.join(out, "index.json"), json)
        Zlib::GzipWriter.open(File.join(out, "index.json.gz")) { |gz| gz.write(json) }
      end
    end
  end
end
