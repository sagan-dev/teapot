# Running Teapot scenarios in CI with JetBrains `ijhttp`

Teapot has no CLI runner of its own yet. A recorded scenario (or any `.http` file) is plain
JetBrains HTTP Client syntax, so JetBrains' official
[`ijhttp`](https://www.jetbrains.com/help/idea/http-client-cli.html) runs it in CI: as a
download (Java 17+) or as the `jetbrains/intellij-http-client` Docker image.

## What `ijhttp` ignores

`ijhttp` runs the same requests, `{{variables}}`, `client.global.set` handlers and
`client.test` / `client.assert` tests. It ignores these Teapot extensions:

| Teapot                                   | In `ijhttp`                                                                  |
|------------------------------------------|------------------------------------------------------------------------------|
| `# @scenario stop-on-failure`            | A comment. Every request is sent; failed tests still fail the run.           |
| `# @scenario fresh-cookies`              | A comment. Cookies follow `ijhttp`'s own handling (a CI runner starts clean). |
| Keychain secrets (`{"keychain": true}`)  | Not available. Pass the values with a private env file built from CI secrets. |
| Schedules and `.teapot/runs/`            | Teapot app only. Use the CI system's own schedule and test reports.          |
| `# @mock`, `# @data`, `# @oauth1`, `# @aws-sigv4`, `# @apq`, `# @batch`, `# @operation`, `# @schema`, `# @ws-protocol`, `# @pre-request-per-row` | See [JetBrains compatibility](../README.md#jetbrains-compatibility). |

Without stop-on-failure, a failing step makes the later steps fail as well. For example,
missing `{{cartId}}` turns every later request into a 4xx. Read the first failure in the report.

## GitHub Actions example

This workflow runs a recorded flow against staging every hour and on demand. The `shop`
environment in `http-client.env.json` holds non-secret values such as `baseUrl` and `email`.
The password comes from a repository secret and goes into a private env file that exists only on
the runner.

```yaml
# .github/workflows/scenario.yml
name: Shop scenario

on:
  schedule:
    - cron: "17 * * * *"     # hourly
  workflow_dispatch:

jobs:
  scenario:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - uses: actions/checkout@v4

      - name: Private env from secrets (never committed)
        env:
          SHOP_PASSWORD: ${{ secrets.SHOP_PASSWORD }}
        run: |
          jq -n --arg p "$SHOP_PASSWORD" '{shop: {password: $p}}' > http-client.private.env.json

      - name: Run shop.http with ijhttp
        run: |
          docker run --rm -v "$PWD:/workdir" -w /workdir jetbrains/intellij-http-client \
            --env-file http-client.env.json \
            --private-env-file http-client.private.env.json \
            --env shop \
            --report \
            shop.http

      - name: Upload the report
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: http-client-report
          path: reports/
```

Notes:

- Point `baseUrl` at a **staging** host. A scheduled "place order" creates a real order on
  every run. Use test payment methods, or end the file with a cleanup request.
- Option names can change between `ijhttp` versions. Run `ijhttp --help` (or the image with
  `--help`) to check them.
- Values that Teapot keeps in the Keychain have to be added as CI secrets in the same way as
  `SHOP_PASSWORD` above.
- To try the sample flow locally, start Teapot's demo server with
  `swift run teapot-graphql-demo` in `Packages/TeapotCore` (it listens on 127.0.0.1:4000). Then run
  `samples/shop.http` with the `shop` environment from `samples/`.
