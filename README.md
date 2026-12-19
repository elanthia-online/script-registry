# Script registry

The list of places Lich scripts come from, and one combined `index.json` built from it. `;repository`
(repository.lic v3) searches and installs from that index. Design: [lich-5#1678](https://github.com/elanthia-online/lich-5/issues/1678) §5.2.

This repository holds no scripts. `registry.yaml` names the sources; the aggregator (`bin/aggregate`)
runs after community-scripts or scripts publishes, when `registry.yaml` or the aggregator changes, and
on an hourly schedule that GitHub often runs hours late. It reads each source's published manifest
or walks its git tree, pins every entry to the commit it was indexed at, and publishes:

- `https://script-registry.elanthia.online/index.json` (and `index.json.gz`)

## Sources and trust

| Trust | Meaning | What `;repository` does |
|---|---|---|
| `curated` | Reviewed by EO under the repository's own rules (`scripts`, `dr-scripts`) | Installs from `scripts`; wins name lookups. `dr-scripts` is listed and searchable, but Lich keeps it updated, so `;repository` never installs it |
| `community` | `community-scripts`: owner updates merge after checks, new scripts are reviewed | Installs |
| `external` | An author's own repository; EO reviews nothing after listing it | Warns, and needs `--allow-external` or a one-time opt-in per source |

A bare name resolves in list order (curated, then community, then external). The index records every
source that has a name, so `;repository` can say when a name exists in more than one place;
`source:name` picks one.

## Adding your repository

Open a pull request that adds a block to `registry.yaml`, using the
[source request template](.github/PULL_REQUEST_TEMPLATE.md):

```yaml
  - id: someauthor
    repo: someauthor/lich-scripts
    branch: main
    path: ""                 # directory holding the .lic files
    game: gs                 # gs | dr | any
    trust: external
    maintainers: [someauthor]
```

The fields are documented at the top of `registry.yaml`, including `manifest`, `games` (per-game
directories) and `cross_game`. `game:` is only a default: a script header's `game:` wins over it.

The team checks that the repository is real, holds Lich scripts with the standard header, and is not
obviously harmful. It does not review the scripts, now or later; `external` tells players that.
Scripts need the header `community-scripts` describes (author, game, tags, version) to be indexed with
their metadata; without one they are still listed, by file name.

## Index format

```json
{
  "generated": 1765900000,
  "sources": [{ "id": "scripts", "repo": "elanthia-online/scripts", "branch": "master", "trust": "curated", "commit": "<sha>", "scripts": 241, "fingerprint": "<hex>" }],
  "collisions": [{ "name": "multi", "game": "dr", "sources": ["dr-scripts", "community"] }],
  "scripts": [{
    "name": "bigshot", "source": "community", "trust": "community", "game": "gs",
    "repo": "elanthia-online/community-scripts", "commit": "<sha>", "path": "scripts/gs/bigshot.lic",
    "url": "https://raw.githubusercontent.com/elanthia-online/community-scripts/<sha>/scripts/gs/bigshot.lic",
    "version": "2.4.0", "author": "Someone", "tags": ["hunting"], "description": "...",
    "size": 123456, "sha256": "...", "last_commit": 1765800000, "owners": ["someone"]
  }]
}
```

`url` points at the pinned commit, so what a client downloads is what was indexed. **Every entry has
a `sha256` of the bytes behind its `url`**, whatever the source: `community-scripts` publishes it;
for the others the aggregator downloads each file at the pinned commit and hashes it. `blob` (git
blob SHA-1, tree and jinx sources) and `digest` (the base64 SHA-1 of the indexed bytes, the format
jinx calls `md5`; jinx sources) are there for older clients; check `sha256`. Fields a source does not provide are absent, not null.

`game` is `gs`, `dr` or `any`: a per-game directory decides it; otherwise a name in the source's
`cross_game` list is `any`; otherwise the script header's `game:`; otherwise the source's `game`.
A collision is a name (ignoring case) that two sources offer to the same game; an `any` script is
offered to both.

A source with a `manifest` must serve it: if it can't be fetched (redirects are followed) or parsed,
the build fails rather than falling back to the git tree. The previous published index is a cache
keyed by git blob, so only changed files are downloaded; `fingerprint` records the source settings
and a digest of `lib/registry/aggregate.rb`, so any change to the aggregator rehashes every file once
(about 50 s) instead of reusing entries derived by older code.

## Running it

```sh
ruby -Ilib test/test_aggregate.rb
GITHUB_TOKEN=... ruby bin/aggregate dist      # the token only raises the API rate limit
PREVIOUS_INDEX="" ruby bin/aggregate dist      # no cache: every tree and jinx file is downloaded and hashed
ruby bin/aggregate dist my-registry.yaml       # another registry file, relative to the repository root
```

Every pull request also gets a dry run of the aggregator in CI (`check`),
so a new source that can't be read shows up before it merges.

## License

BSD 3-Clause, see [LICENSE](LICENSE).
