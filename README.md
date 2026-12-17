# Script registry

The list of places Lich scripts come from, and one combined `index.json` built from it. `;depot`
searches and installs from that index. Design: [lich-5#1678](https://github.com/elanthia-online/lich-5/issues/1678) §5.2.

This repository holds no scripts. `registry.yaml` names the sources; the aggregator (`bin/aggregate`,
run hourly, when community-scripts publishes, and when the list changes) reads each source's published manifest
or walks its git tree, pins every entry to the commit it was indexed at, and publishes:

- `https://elanthia-online.github.io/script-registry/index.json` (and `index.json.gz`)

## Sources and trust

| Trust | Meaning | What `;depot` does |
|---|---|---|
| `curated` | Reviewed by EO under the repository's own rules (`scripts`, `dr-scripts`) | Installs; wins name lookups |
| `community` | `community-scripts`: owner updates merge after checks, new scripts are reviewed | Installs |
| `external` | An author's own repository; EO reviews nothing after listing it | Warns, and needs `--allow-external` or a one-time opt-in per source |

A bare name resolves in list order (curated, then community, then external). The index records every
source that has a name, so `;depot` can say when a name exists in more than one place;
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

The team checks that the repository is real, holds Lich scripts with the standard header, and is not
obviously harmful. It does not review the scripts, now or later; `external` tells players that.
Scripts need the header `community-scripts` describes (author, game, tags, version) to be indexed with
their metadata; without one they are still listed, by file name.

## Index format

```json
{
  "generated": 1765900000,
  "sources": [{ "id": "scripts", "repo": "elanthia-online/scripts", "branch": "master", "trust": "curated", "commit": "<sha>", "scripts": 238 }],
  "collisions": [{ "name": "forge", "game": "gs", "sources": ["community", "someauthor"] }],
  "scripts": [{
    "name": "bigshot", "source": "community", "trust": "community", "game": "gs",
    "repo": "elanthia-online/community-scripts", "commit": "<sha>", "path": "scripts/gs/bigshot.lic",
    "url": "https://raw.githubusercontent.com/elanthia-online/community-scripts/<sha>/scripts/gs/bigshot.lic",
    "version": "2.4.0", "author": "Someone", "tags": ["hunting"], "description": "...",
    "size": 123456, "sha256": "...", "last_commit": 1765800000, "owners": ["someone"]
  }]
}
```

`url` points at the pinned commit, so what a client downloads is what was indexed. Fields a source
does not provide are absent, not null.

## Running it

```sh
ruby -Ilib test/test_aggregate.rb
GITHUB_TOKEN=... ruby bin/aggregate dist      # the token only raises the API rate limit
```

## License

BSD 3-Clause, see [LICENSE](LICENSE).
