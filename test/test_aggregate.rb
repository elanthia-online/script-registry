# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/registry/aggregate"

class TestAggregate < Minitest::Test
  A = Registry::Aggregate

  def fake_fetch(responses)
    ->(url, _token) { responses.fetch(url) { raise "unexpected GET #{url}" } }
  end

  def test_manifest_and_tree_sources_and_collisions
    registry = { "sources" => [
      { "id" => "scripts", "repo" => "eo/scripts", "branch" => "master", "path" => "scripts", "game" => "any", "trust" => "curated", "manifest" => "https://x/manifest.json" },
      { "id" => "community", "repo" => "eo/community-scripts", "branch" => "main", "path" => "scripts", "trust" => "community", "manifest" => "https://y/index.json",
        "games" => { "gs" => "scripts/gs", "dr" => "scripts/dr" } },
      { "id" => "ext", "repo" => "someone/lich", "branch" => "main", "path" => "", "trust" => "external", "maintainers" => ["someone"] }
    ] }
    responses = {
      "https://api.github.com/repos/eo/scripts/commits/master" => { sha: "a" * 40 }.to_json,
      "https://x/manifest.json" => { available: [{ file: "/assets/foo.lic", type: "script", md5: "m", version: "1.0", author: "A", tags: ["t"] },
                                                 { file: "/assets/gameobj-data.xml", type: "data" }] }.to_json,
      "https://api.github.com/repos/eo/community-scripts/commits/main" => { sha: "b" * 40 }.to_json,
      "https://y/index.json" => { scripts: [{ name: "foo", path: "scripts/gs/foo.lic", game: "gs", version: "2.0", author: "B", tags: [], owners: ["b"] },
                                            { name: "bar", path: "scripts/dr/bar.lic", game: "dr", version: "1", author: "C", tags: [] }] }.to_json,
      "https://api.github.com/repos/someone/lich/commits/main" => { sha: "c" * 40 }.to_json,
      "https://api.github.com/repos/someone/lich/git/trees/#{'c' * 40}?recursive=1" => { truncated: false, tree: [
        { type: "blob", path: "baz.lic", sha: "s1", size: 10 }, { type: "blob", path: "sub/nope.lic", sha: "s2", size: 1 }, { type: "blob", path: "README.md", sha: "s3", size: 1 }
      ] }.to_json,
      "https://raw.githubusercontent.com/someone/lich/#{'c' * 40}/baz.lic" => "=begin\n  Baz does things.\n  author: Z\n  game: DR\n  version: 0.3\n=end\n"
    }
    index = A.build(registry, fetch: fake_fetch(responses), now: 1)
    names = index["scripts"].map { |e| [e["source"], e["name"], e["game"]] }
    assert_equal [["scripts", "foo", "any"], ["community", "foo", "gs"], ["community", "bar", "dr"], ["ext", "baz", "dr"]], names
    baz = index["scripts"].last
    assert_equal "Z", baz["author"]
    assert_equal "0.3", baz["version"]
    assert_equal "Baz does things.", baz["description"]
    assert_equal "https://raw.githubusercontent.com/someone/lich/#{'c' * 40}/baz.lic", baz["url"]
    assert_equal "external", baz["trust"]
    assert_equal [{ "id" => "scripts", "trust" => "curated", "scripts" => 1 }], index["sources"].first(1).map { |s| s.slice("id", "trust", "scripts") }
    # "foo" exists in scripts (any) and community (gs): different game keys, so not a collision here
    assert_empty index["collisions"]
  end

  def test_collision_same_game
    registry = { "sources" => [
      { "id" => "a", "repo" => "o/a", "branch" => "main", "path" => "", "game" => "gs", "trust" => "curated", "manifest" => "https://a/m.json" },
      { "id" => "b", "repo" => "o/b", "branch" => "main", "path" => "", "game" => "gs", "trust" => "external", "manifest" => "https://b/m.json" }
    ] }
    responses = {
      "https://api.github.com/repos/o/a/commits/main" => { sha: "1" * 40 }.to_json,
      "https://api.github.com/repos/o/b/commits/main" => { sha: "2" * 40 }.to_json,
      "https://a/m.json" => { available: [{ file: "/assets/Foo.lic", type: "script" }] }.to_json,
      "https://b/m.json" => { available: [{ file: "/assets/foo.lic", type: "script" }] }.to_json
    }
    index = A.build(registry, fetch: fake_fetch(responses), now: 1)
    assert_equal [{ "name" => "foo", "game" => "gs", "sources" => %w[a b] }], index["collisions"]
  end

def test_unreachable_manifest_falls_back_to_tree
  registry = { "sources" => [{ "id" => "c", "repo" => "o/c", "branch" => "main", "path" => "scripts", "trust" => "community",
                               "manifest" => "https://c/index.json", "games" => { "gs" => "scripts/gs", "dr" => "scripts/dr" } }] }
  responses = {
    "https://api.github.com/repos/o/c/commits/main" => { sha: "d" * 40 }.to_json,
    "https://api.github.com/repos/o/c/git/trees/#{'d' * 40}?recursive=1" => { truncated: false, tree: [
      { type: "blob", path: "scripts/gs/foo.lic", sha: "s", size: 5 }, { type: "blob", path: "scripts/dr/bar.lic", sha: "s", size: 5 }, { type: "blob", path: "bin/validate", sha: "s", size: 5 }
    ] }.to_json,
    "https://raw.githubusercontent.com/o/c/#{'d' * 40}/scripts/gs/foo.lic" => "# author: A\n# version: 1\n",
    "https://raw.githubusercontent.com/o/c/#{'d' * 40}/scripts/dr/bar.lic" => "x = 1\n"
  }
  fetch = ->(url, tok) { url == "https://c/index.json" ? raise("GET #{url}: 404") : fake_fetch(responses).call(url, tok) }
  index = nil
  _, err = capture_io { index = A.build(registry, fetch: fetch, now: 1) }
  assert_match(/walking the tree/, err)
  assert_equal [["foo", "gs", "1"], ["bar", "dr", nil]], index["scripts"].map { |e| [e["name"], e["game"], e["version"]] }
end

def test_bad_trust_rejected
    assert_raises(ArgumentError) { A.build({ "sources" => [{ "id" => "x", "repo" => "o/x", "branch" => "main", "path" => "", "trust" => "friend" }] }, fetch: ->(*) { "" }) }
  end

  COMMUNITY = { "id" => "community", "repo" => "eo/community-scripts", "branch" => "main", "path" => "scripts", "trust" => "community",
                "manifest" => "https://y/index.json", "games" => { "gs" => "scripts/gs", "dr" => "scripts/dr" } }.freeze

  def test_community_urls_use_the_commit_its_index_was_built_from
    built = "d" * 40
    responses = {
      "https://api.github.com/repos/eo/community-scripts/commits/main" => { sha: "e" * 40 }.to_json,
      "https://y/index.json" => { commit: built, scripts: [{ name: "foo", path: "scripts/gs/foo.lic", game: "gs", sha256: "x" }] }.to_json
    }
    foo = A.build({ "sources" => [COMMUNITY] }, fetch: fake_fetch(responses), now: 1)["scripts"].first
    assert_equal built, foo["commit"]
    assert_equal "https://raw.githubusercontent.com/eo/community-scripts/#{built}/scripts/gs/foo.lic", foo["url"]
  end

  def test_a_manifest_path_outside_the_source_falls_back_to_the_tree
    head = "e" * 40
    responses = {
      "https://api.github.com/repos/eo/community-scripts/commits/main" => { sha: head }.to_json,
      "https://y/index.json" => { scripts: [{ name: "evil", path: "scripts/gs/../../../other/repo/main/x.lic", game: "gs" }] }.to_json,
      "https://api.github.com/repos/eo/community-scripts/git/trees/#{head}?recursive=1" => { truncated: false, tree: [
        { type: "blob", path: "scripts/gs/real.lic", sha: "s", size: 3 }
      ] }.to_json,
      "https://raw.githubusercontent.com/eo/community-scripts/#{head}/scripts/gs/real.lic" => "x\n"
    }
    out, = capture_io { @names = A.build({ "sources" => [COMMUNITY] }, fetch: fake_fetch(responses), now: 1)["scripts"].map { |e| e["path"] } }
    assert_equal ["scripts/gs/real.lic"], @names
    assert_empty out
  end

  def test_allowed_path
    src = A::Source.new(**COMMUNITY.transform_keys(&:to_sym))
    assert A.allowed_path?(src, "scripts/gs/foo.lic")
    refute A.allowed_path?(src, "scripts/gs/sub/foo.lic")
    refute A.allowed_path?(src, "scripts/gs/../dr/foo.lic")
    refute A.allowed_path?(src, "other/foo.lic")
    refute A.allowed_path?(src, "scripts/gs/foo.txt")
    flat = A::Source.new(id: "x", repo: "a/b", branch: "main", path: "", trust: "external")
    assert A.allowed_path?(flat, "foo.lic")
    refute A.allowed_path?(flat, "dir/foo.lic")
  end
end
