# frozen_string_literal: true

require "minitest/autorun"
require "digest"
require "json"
require "yaml"
require_relative "../lib/registry/aggregate"

class TestAggregate < Minitest::Test
  A = Registry::Aggregate

  # Records every URL fetched, so tests can check what was (not) downloaded.
  def fake_fetch(responses, log = [])
    lambda do |url, _token|
      log << url
      body = responses.fetch(url) { raise "unexpected GET #{url}" }
      raise body if body.is_a?(Exception)

      body
    end
  end

  def tree_json(*files)
    { truncated: false, tree: files.map { |path, sha, size| { type: "blob", path: path, sha: sha, size: size || 1 } } }.to_json
  end

  SCRIPTS = { "id" => "scripts", "repo" => "eo/scripts", "branch" => "master", "path" => "scripts", "game" => "gs",
              "cross_game" => %w[go2], "trust" => "curated", "manifest" => "https://x/manifest.json" }.freeze
  COMMUNITY = { "id" => "community", "repo" => "eo/community-scripts", "branch" => "main", "path" => "scripts", "trust" => "community",
                "manifest" => "https://y/index.json", "games" => { "gs" => "scripts/gs", "dr" => "scripts/dr", "any" => "scripts/any" } }.freeze

  FOO = "=begin\n  author: A\n  game: Gemstone\n  version: 1.0\n=end\n"
  GO2 = "=begin\n  game: gemstone\n=end\n"
  ANYWHERE = "=begin\n  game: all\n=end\n"
  BARE = "echo 1\n"

  def scripts_responses(sha = "a" * 40)
    {
      "https://api.github.com/repos/eo/scripts/commits/master" => { sha: sha }.to_json,
      "https://x/manifest.json" => { available: [
        { file: "/assets/foo.lic", type: "script", md5: Digest::SHA1.base64digest(FOO), version: "1.0", author: "A", tags: ["t"] },
        { file: "/assets/go2.lic", type: "script", md5: "stale", version: "2" },
        { file: "/assets/anywhere.lic", type: "script" },
        { file: "/assets/bare.lic", type: "script" },
        { file: "/assets/gone.lic", type: "script" },
        { file: "/assets/gameobj-data.xml", type: "data" }
      ] }.to_json,
      "https://api.github.com/repos/eo/scripts/git/trees/#{sha}?recursive=1" =>
        tree_json(["scripts/foo.lic", "b1", 10], ["scripts/go2.lic", "b2"], ["scripts/anywhere.lic", "b3"], ["scripts/bare.lic", "b4"], ["README.md", "b5"]),
      "https://raw.githubusercontent.com/eo/scripts/#{sha}/scripts/foo.lic" => FOO,
      "https://raw.githubusercontent.com/eo/scripts/#{sha}/scripts/go2.lic" => GO2,
      "https://raw.githubusercontent.com/eo/scripts/#{sha}/scripts/anywhere.lic" => ANYWHERE,
      "https://raw.githubusercontent.com/eo/scripts/#{sha}/scripts/bare.lic" => BARE
    }
  end

  def build(sources, responses, log = [], previous: nil)
    index = nil
    _, err = capture_io { index = A.build({ "sources" => sources }, fetch: fake_fetch(responses, log), now: 1, previous: previous) }
    [index, err]
  end

  def test_jinx_source_gets_sha256_game_and_blob_from_the_indexed_commit
    index, err = build([SCRIPTS], scripts_responses)
    by = index["scripts"].to_h { |e| [e["name"], e] }
    assert_equal %w[foo go2 anywhere bare], by.keys, "gone.lic isn't at the commit, and .xml isn't a script"
    assert_match(/gone\.lic is in the manifest but not at/, err)
    assert_equal({ "foo" => "gs", "go2" => "any", "anywhere" => "any", "bare" => "gs" }, by.transform_values { |e| e["game"] },
                 "header game, cross_game over the header, 'all' is any, source default without a header")
    { "foo" => FOO, "go2" => GO2, "anywhere" => ANYWHERE, "bare" => BARE }.each do |n, bytes|
      assert_equal Digest::SHA256.hexdigest(bytes), by[n]["sha256"]
    end
    assert_equal "b1", by["foo"]["blob"]
    assert_equal 10, by["foo"]["size"]
    assert_equal Digest::SHA1.base64digest(FOO), by["foo"]["digest"]
    assert_equal Digest::SHA1.base64digest(GO2), by["go2"]["digest"], "digest is the indexed bytes' SHA-1, not the manifest's stale md5"
    assert_equal ["t"], by["foo"]["tags"]
  end

  def test_unchanged_blobs_are_not_downloaded_again
    first, = build([SCRIPTS], scripts_responses)
    log = []
    second, = build([SCRIPTS], scripts_responses("f" * 40), log, previous: first)
    assert_empty log.grep(/raw\.githubusercontent/), "every blob is unchanged"
    assert_equal first["scripts"].map { |e| e.values_at("name", "game", "sha256", "digest") },
                 second["scripts"].map { |e| e.values_at("name", "game", "sha256", "digest") }
    assert(second["scripts"].all? { |e| e["url"].include?("f" * 40) })
  end

  # The hourly run can land between a push and the Pages redeploy: the
  # manifest's md5 is then stale. The next run, with the manifest caught up
  # and every blob cached, must publish what a cold run would.
  def test_a_lagging_manifest_leaves_nothing_behind
    lagged = scripts_responses
    manifest = JSON.parse(lagged["https://x/manifest.json"])
    manifest["available"][0]["md5"] = "old-md5"
    lagged["https://x/manifest.json"] = manifest.to_json
    first, = build([SCRIPTS], lagged)
    warm, = build([SCRIPTS], scripts_responses, previous: first)
    cold, = build([SCRIPTS], scripts_responses)
    assert_equal cold["scripts"], warm["scripts"]
    assert_equal Digest::SHA1.base64digest(FOO), warm["scripts"].find { |e| e["name"] == "foo" }["digest"]
  end

  def test_a_change_to_the_aggregator_invalidates_the_cache
    first, = build([SCRIPTS], scripts_responses)
    assert_equal A.cache_for(Registry::Aggregate::Source.new(**SCRIPTS.transform_keys(&:to_sym)), first).size, 4
    src = Registry::Aggregate::Source.new(**SCRIPTS.transform_keys(&:to_sym))
    assert_empty A.cache_for(src, first, rules: "an edited aggregate.rb"), "entries derived by other code aren't reused"
    assert_equal Digest::SHA256.file(File.expand_path("../lib/registry/aggregate.rb", __dir__)).hexdigest, A::RULES
  end

  def test_changed_blob_or_changed_rules_download_again
    first, = build([SCRIPTS], scripts_responses)
    responses = scripts_responses
    responses["https://api.github.com/repos/eo/scripts/git/trees/#{'a' * 40}?recursive=1"] =
      tree_json(["scripts/foo.lic", "NEW", 10], ["scripts/go2.lic", "b2"], ["scripts/anywhere.lic", "b3"], ["scripts/bare.lic", "b4"])
    log = []
    build([SCRIPTS], responses, log, previous: first)
    assert_equal ["https://raw.githubusercontent.com/eo/scripts/#{'a' * 40}/scripts/foo.lic"], log.grep(/raw\.githubusercontent/)

    log = []
    second, = build([SCRIPTS.merge("cross_game" => [])], scripts_responses, log, previous: first)
    assert_equal 4, log.grep(/raw\.githubusercontent/).size, "a changed source setting invalidates its cache"
    assert_equal "gs", second["scripts"].find { |e| e["name"] == "go2" }["game"]
  end

  def test_tree_source_gets_sha256_and_header_fields
    ext = { "id" => "ext", "repo" => "someone/lich", "branch" => "main", "path" => "", "trust" => "external", "maintainers" => ["someone"] }
    baz = "=begin\n  Baz does things.\n  author: Z\n  game: DR\n  version: 0.3\n=end\n"
    responses = {
      "https://api.github.com/repos/someone/lich/commits/main" => { sha: "c" * 40 }.to_json,
      "https://api.github.com/repos/someone/lich/git/trees/#{'c' * 40}?recursive=1" =>
        tree_json(["baz.lic", "s1", 10], ["sub/nope.lic", "s2"], ["README.md", "s3"]),
      "https://raw.githubusercontent.com/someone/lich/#{'c' * 40}/baz.lic" => baz
    }
    index, = build([ext], responses)
    e = index["scripts"].first
    assert_equal 1, index["scripts"].size
    assert_equal ["baz", "dr", "Z", "0.3", "Baz does things.", "external"], e.values_at("name", "game", "author", "version", "description", "trust")
    assert_equal Digest::SHA256.hexdigest(baz), e["sha256"]
    assert_equal "https://raw.githubusercontent.com/someone/lich/#{'c' * 40}/baz.lic", e["url"]
    assert_equal [{ "id" => "ext", "maintainers" => ["someone"] }], index["sources"].map { |s| s.slice("id", "maintainers") }
  end

  def test_per_game_directory_wins_over_the_header
    tree_src = COMMUNITY.except("manifest")
    responses = {
      "https://api.github.com/repos/eo/community-scripts/commits/main" => { sha: "d" * 40 }.to_json,
      "https://api.github.com/repos/eo/community-scripts/git/trees/#{'d' * 40}?recursive=1" => tree_json(["scripts/dr/burst.lic", "s"]),
      "https://raw.githubusercontent.com/eo/community-scripts/#{'d' * 40}/scripts/dr/burst.lic" => "# game: gemstone\n"
    }
    index, = build([tree_src], responses)
    assert_equal "dr", index["scripts"].first["game"]
  end

  def test_community_any_directory_lists_a_script_for_both_games
    responses = {
      "https://api.github.com/repos/eo/community-scripts/commits/main" => { sha: "e" * 40 }.to_json,
      "https://y/index.json" => { scripts: [{ name: "queen", path: "scripts/any/queen.lic", game: "any", sha256: "x" }] }.to_json
    }
    queen = build([COMMUNITY], responses).first["scripts"].first
    assert_equal "any", queen["game"]
    assert_equal "scripts/any/queen.lic", queen["path"]

    tree_src = COMMUNITY.except("manifest")
    responses = {
      "https://api.github.com/repos/eo/community-scripts/commits/main" => { sha: "d" * 40 }.to_json,
      "https://api.github.com/repos/eo/community-scripts/git/trees/#{'d' * 40}?recursive=1" => tree_json(["scripts/any/queen.lic", "s"]),
      "https://raw.githubusercontent.com/eo/community-scripts/#{'d' * 40}/scripts/any/queen.lic" => "# game: gemstone\n"
    }
    assert_equal "any", build([tree_src], responses).first["scripts"].first["game"], "the any/ directory wins over the header"
  end

  def test_unusable_manifest_fails_the_build
    responses = { "https://api.github.com/repos/eo/community-scripts/commits/main" => { sha: "d" * 40 }.to_json,
                  "https://y/index.json" => RuntimeError.new("GET https://y/index.json: 301") }
    e = assert_raises(RuntimeError) { A.build({ "sources" => [COMMUNITY] }, fetch: fake_fetch(responses), now: 1) }
    assert_match(/community: manifest .* unusable: GET .*301/, e.message)

    responses["https://y/index.json"] = "<html>not json"
    assert_raises(RuntimeError) { A.build({ "sources" => [COMMUNITY] }, fetch: fake_fetch(responses), now: 1) }
  end

  def test_a_manifest_path_outside_the_source_fails_the_build
    responses = {
      "https://api.github.com/repos/eo/community-scripts/commits/main" => { sha: "e" * 40 }.to_json,
      "https://y/index.json" => { scripts: [{ name: "evil", path: "scripts/gs/../../../other/repo/main/x.lic", game: "gs", sha256: "x" }] }.to_json
    }
    e = assert_raises(RuntimeError) { A.build({ "sources" => [COMMUNITY] }, fetch: fake_fetch(responses), now: 1) }
    assert_match(/outside the source's directories/, e.message)
  end

  def test_a_community_manifest_entry_without_sha256_fails_the_build
    responses = {
      "https://api.github.com/repos/eo/community-scripts/commits/main" => { sha: "e" * 40 }.to_json,
      "https://y/index.json" => { scripts: [{ name: "foo", path: "scripts/gs/foo.lic", game: "gs" }] }.to_json
    }
    assert_raises(RuntimeError) { A.build({ "sources" => [COMMUNITY] }, fetch: fake_fetch(responses), now: 1) }
  end

  def test_community_urls_use_the_commit_its_index_was_built_from
    built = "d" * 40
    responses = {
      "https://api.github.com/repos/eo/community-scripts/commits/main" => { sha: "e" * 40 }.to_json,
      "https://y/index.json" => { commit: built, scripts: [{ name: "foo", path: "scripts/gs/foo.lic", game: "gs", sha256: "x" }] }.to_json
    }
    log = []
    foo = build([COMMUNITY], responses, log).first["scripts"].first
    assert_equal built, foo["commit"]
    assert_equal "https://raw.githubusercontent.com/eo/community-scripts/#{built}/scripts/gs/foo.lic", foo["url"]
    assert_equal "x", foo["sha256"]
    assert_empty log.grep(/raw\.githubusercontent|trees/), "a manifest with sha256 needs no downloads"
  end

  def test_collisions_count_any_against_both_games
    e = ->(name, game, source) { { "name" => name, "game" => game, "source" => source } }
    got = A.collisions([
                         e.("alchemy", "any", "scripts"), e.("alchemy", "dr", "dr-scripts"),
                         e.("Multi", "any", "community"), e.("multi", "dr", "dr-scripts"),
                         e.("noop", "gs", "scripts"), e.("noop", "dr", "dr-scripts"),
                         e.("x", "any", "a"), e.("x", "any", "b"),
                         e.("forge", "gs", "a"), e.("forge", "dr", "a"), e.("forge", "gs", "b")
                       ])
    assert_equal [
      { "name" => "alchemy", "game" => "dr", "sources" => %w[scripts dr-scripts] },
      { "name" => "multi", "game" => "dr", "sources" => %w[community dr-scripts] },
      { "name" => "x", "game" => "any", "sources" => %w[a b] },
      { "name" => "forge", "game" => "gs", "sources" => %w[a b] }
    ], got, "gs vs dr is not a collision; one source with both games is not a collision"
  end

  def test_game_names
    { "gs4" => "gs", "Gemstone IV" => "gs", "GSIV" => "gs", "DragonRealms" => "dr", "All" => "any", "Gemstone (any)" => "gs", "pong" => nil }.each do |raw, want|
      got = A.header("=begin\n  game: #{raw}\n=end\n")[:game]
      want ? assert_equal(want, got, raw) : assert_nil(got, raw)
    end
  end

  def test_bad_trust_rejected
    assert_raises(ArgumentError) { A.build({ "sources" => [{ "id" => "x", "repo" => "o/x", "branch" => "main", "path" => "", "trust" => "friend" }] }, fetch: ->(*) { "" }) }
  end

  def test_allowed_path
    src = A::Source.new(**COMMUNITY.transform_keys(&:to_sym))
    assert A.allowed_path?(src, "scripts/gs/foo.lic")
    assert A.allowed_path?(src, "scripts/any/foo.lic")
    refute A.allowed_path?(src, "scripts/gs/sub/foo.lic")
    refute A.allowed_path?(src, "scripts/gs/../dr/foo.lic")
    refute A.allowed_path?(src, "other/foo.lic")
    refute A.allowed_path?(src, "scripts/gs/foo.txt")
    flat = A::Source.new(id: "x", repo: "a/b", branch: "main", path: "", trust: "external")
    assert A.allowed_path?(flat, "foo.lic")
    refute A.allowed_path?(flat, "dir/foo.lic")
  end

  # The fixtures above copy registry.yaml's settings; this reads the real file,
  # so dropping a directory from it (community's any/, say) fails here even
  # while the live manifest has nothing in that directory yet
  def test_the_real_registry_admits_every_community_directory
    sources = YAML.safe_load_file(File.expand_path("../registry.yaml", __dir__))["sources"]
    community = A::Source.new(**sources.find { |x| x["id"] == "community" }.transform_keys(&:to_sym))
    %w[gs dr any].each do |game|
      assert A.allowed_path?(community, "scripts/#{game}/foo.lic"), "registry.yaml must list scripts/#{game}"
    end
    responses = {
      "https://y/index.json" => { scripts: %w[gs dr any].map { |g| { name: "foo", path: "scripts/#{g}/foo.lic", game: g, sha256: "x" } } }.to_json
    }
    got = A.from_manifest(community.dup.tap { |c| c.manifest = "https://y/index.json" }, "e" * 40, fake_fetch(responses), nil, {})
    assert_equal %w[gs dr any], got.map { |e| e["game"] }
  end

  def test_raw_urls_encode_names
    src = A::Source.new(id: "x", repo: "a/b", branch: "main", path: "", trust: "external")
    assert_equal "https://raw.githubusercontent.com/a/b/#{'1' * 40}/dir/my%20script%23.lic", A.raw_url(src, "1" * 40, "dir/my script#.lic")
  end
end

# http_get against a local stand-in for Net::HTTP: redirects, https only, limit.
class TestHttpGet < Minitest::Test
  A = Registry::Aggregate
  Resp = Struct.new(:klass, :location, :body, :code) do
    def is_a?(k) = klass <= k
    def [](h) = h == "location" ? location : nil
  end

  def with_responses(map)
    seen = []
    fake = lambda do |host, _port, **_opts, &blk|
      conn = Object.new
      conn.define_singleton_method(:request) do |req|
        seen << [host, req.path, req["Authorization"]]
        map.fetch("#{host}#{req.path}")
      end
      blk.call(conn)
    end
    original = Net::HTTP.method(:start)
    Net::HTTP.define_singleton_method(:start, &fake)
    begin
      yield seen
    ensure
      Net::HTTP.define_singleton_method(:start, original)
    end
  end

  def test_follows_redirects_and_keeps_the_token_on_api_github_only
    map = {
      "old.github.io/index.json" => Resp.new(Net::HTTPMovedPermanently, "https://new.example/index.json", nil, "301"),
      "new.example/index.json" => Resp.new(Net::HTTPOK, nil, "ok", "200")
    }
    with_responses(map) do |seen|
      assert_equal "ok", A.http_get("https://old.github.io/index.json", "TOKEN")
      assert(seen.all? { |_, _, auth| auth.nil? })
    end
  end

  def test_refuses_http_and_too_many_redirects
    loop_map = { "a.example/x" => Resp.new(Net::HTTPFound, "/x", nil, "302") }
    with_responses(loop_map) { assert_raises(RuntimeError) { A.http_get("https://a.example/x", nil) } }
    down = { "a.example/x" => Resp.new(Net::HTTPMovedPermanently, "http://a.example/y", nil, "301") }
    with_responses(down) { assert_match(/not https/, assert_raises(RuntimeError) { A.http_get("https://a.example/x", nil) }.message) }
  end

  def test_error_status_raises
    with_responses("a.example/x" => Resp.new(Net::HTTPNotFound, nil, nil, "404")) do
      assert_match(/404/, assert_raises(RuntimeError) { A.http_get("https://a.example/x", nil) }.message)
    end
  end
end
