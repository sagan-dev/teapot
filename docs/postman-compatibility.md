# Postman compatibility

Teapot imports Postman Collection v2.0 / v2.1 files (and Postman environment exports) into
JetBrains-format `.http` files and `http-client.env.json` / `http-client.private.env.json`.
`pm.*` scripts are translated to the JetBrains `client.*` / `response.*` API; whatever has no
equivalent is commented out with a `// TODO(postman):` line and listed in the import report.

## Compatibility corpus

Public collections are downloaded at test time (nothing is committed), imported and run live
against their public APIs: sequentially, with a 400 ms pause between requests, `DELETE` requests
skipped. Run it yourself with:

```sh
cd Packages/TeapotCore
TEAPOT_CORPUS_CACHE=/path/to/cache swift test --filter PostmanCorpus
```

`results.md` and `details.md` (every warning, failed test and error) are written to the cache folder.

Results of 2026-12-17:

| Collection | Requests imported | Scripts fully translated | TODO lines | Sent | Skipped | 2xx/3xx | Other 4xx | 429/5xx | Errors | Tests passed |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Postman Echo | 22 | 22/22 | 0 | 21 | 1 | 19 | 2 | 0 | 0 | 57/59 |
| JSONPlaceholder | 9 | 0/0 | 0 | 8 | 1 | 8 | 0 | 0 | 0 | 0/0 |
| PokeAPI | 11 | 0/0 | 0 | 11 | 0 | 11 | 0 | 0 | 0 | 0/0 |
| Rick and Morty | 14 | 0/0 | 0 | 14 | 0 | 14 | 0 | 0 | 0 | 0/0 |
| Countries GraphQL | 3 | 3/3 | 0 | 3 | 0 | 3 | 0 | 0 | 0 | 7/7 |
| Restful Booker | 41 | 20/57 | 242 | 38 | 3 | 28 | 7 | 1 | 2 | 63/86 |
| ReqRes | 10 | 8/10 | 2 | 9 | 1 | 6 | 3 | 0 | 0 | 20/20 |
| **Total** | **110** | **53/92** | **244** | **104** | **6** | **89** | **12** | **1** | **2** | **147/172** |

Columns: *Scripts fully translated* counts pre-request and test scripts without any TODO line;
*Other 4xx* includes the collections' own negative tests (expected 400/404 responses);
*429/5xx* are rate limits and server errors of the public services, not importer failures;
*Errors* are requests that could not be built or sent, or whose response script threw.

What the remaining failures are:

- **Postman Echo** — Digest and OAuth 1.0 auth are not supported yet (the requests are imported
  without auth and get 401; both are reported as warnings).
- **Restful Booker** — the collection uses `pm.request.headers.upsert` in pre-request scripts,
  `xml2js` via `require()`, `tv4` and `postman.setNextRequest`, which have no JetBrains equivalent
  (commented out as TODO lines); `baseUrl` comes from a Postman environment that is not published
  with the collection, so the corpus supplies it. Several of its tests check server behaviour
  that the public instance does not have (form-urlencoded bodies, `additionalneeds`).
- **ReqRes** — `pm.response.responseTime` is not available to JetBrains scripts (2 TODO lines).

Importer fixes that came out of the corpus: bodies of `GET`/`HEAD` requests are pruned like
Postman does (unless `disableBodyPruning`), `responseBody.has(…)` is translated, scripts that
declare their own `response` / `request` / `client` variables are renamed so the JetBrains
objects stay reachable, and `${…}` inside template literals no longer confuses the TODO commenting.

## Sources

| Collection | Source |
|---|---|
| Postman Echo | <https://github.com/postmanlabs/newman/blob/HEAD/test/integration/echo-v2.postman_collection.json> |
| JSONPlaceholder | <https://github.com/eviltester/automating-rest-api/blob/HEAD/api-frontends/postman/collections/jsonplaceholder.typicode.com.postman_collection.json> |
| PokeAPI | <https://github.com/automateyournetwork/PythonPostmanPokemon/blob/HEAD/postman/PokeAPI.postman_collection.json> |
| Rick and Morty | <https://github.com/loopDelicious/rick-and-morty-postman> |
| Countries GraphQL | <https://github.com/dsolisp/PostmanProject/blob/HEAD/collections/04-expert/Module-07-GraphQL-Advanced.postman_collection.json> |
| Restful Booker | <https://github.com/evenevanlinden/restful-booker-api-test-collection> |
| ReqRes | <https://github.com/MILIND-SINGHAL/Reqres-API-Automated-Testing-Suite> |

## What is translated

| Postman | Teapot / JetBrains |
|---|---|
| Folders | one `.http` file per top-level folder, nested folders as `# Folder:` comments |
| Body modes raw / urlencoded / form-data / file / GraphQL | body text, `< ./file` references, `GRAPHQL` requests |
| Auth bearer / basic / API key (inherited) | headers or query parameters |
| Auth OAuth 2.0 | a `Security.Auth` profile and `{{$auth.token("id")}}` |
| Collection variables | `$shared` in `http-client.env.json` (secrets → private file) |
| `pm.environment` / `pm.collectionVariables` / `pm.globals` / `pm.variables` | `client.global` (reads fall back to `request.environment`) |
| `pm.test`, `pm.expect(…)` chains, `pm.response.to.*` | `client.test`, `client.assert` |
| `pm.response.json/text/code/headers/cookies` | `response.body/status/headers/cookies()` |
| Legacy `tests[…]`, `responseBody`, `responseCode`, `postman.setGlobalVariable` | translated |
| Dynamic variables (`{{$guid}}`, `{{$timestamp}}`, `{{$randomInt}}`, …) | JetBrains `{{$uuid}}`, `{{$timestamp}}`, `{{$random.*}}` |
| `pm.sendRequest`, `setNextRequest`, `iterationData`, `require()`, lodash, tv4, CryptoJS | `// TODO(postman):` |
