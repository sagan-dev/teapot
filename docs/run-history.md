# Run history format (`.teapot/runs/`)

Teapot writes every scheduled run, every **Run Now** in Schedules and every **Run All** on a
`# @scenario` file into the opened folder:

```
.teapot/runs/<file-stem>/<timestamp>-<environment>.json
```

- `<file-stem>` is the `.http` file's path relative to the folder, without the extension, with `/`
  written as `--`. For example, `api/shop.http` becomes `api--shop`.
- `<timestamp>` is the UTC start time in `yyyyMMdd'T'HHmmss.SSS'Z'` form, for example
  `20270115T080000.000Z`. Sorting the names sorts the runs by time.
- `<environment>` is the environment name, or `no-env` when there is none.
- Both parts are reduced to `[A-Za-z0-9._-]`; any other character becomes `_`.
- If two runs get the same name, the second one gets a `-2` suffix.
- Only the newest **200** runs of each file are kept. Older run files are deleted after each write.

The format is meant to be read by other devices. When the folder lives in iCloud Drive, a
future iPhone app can show the latest runs written by the Mac's scheduler. `TeapotCore` reads and
writes the format with `RunLog`, on every platform.

## File contents (format version 1)

The file is JSON with sorted keys, pretty-printed, with ISO-8601 dates.

```json
{
  "duration" : 0.036,
  "environment" : "shop",
  "file" : "shop.http",
  "formatVersion" : 1,
  "id" : "B5127331-6C7C-448D-BC25-52A958A7C678",
  "passed" : true,
  "passedSteps" : 9,
  "scheduleID" : "B9BD7734-2F21-4660-8ED5-45785450EEA9",
  "startedAt" : "2027-01-15T08:00:00Z",
  "stepResults" : [
    {
      "duration" : 0.0019,
      "excerpt" : "{\"expiresIn\":3600,\"token\":\"••••••\",\"tokenType\":\"Bearer\", …",
      "failedTests" : [ ],
      "index" : 2,
      "method" : "POST",
      "name" : "3. POST /shop/api/login",
      "passed" : true,
      "status" : 200
    }
  ],
  "steps" : 9,
  "trigger" : "schedule"
}
```

Optional keys without a value (`failedStep`, `status`, `message`, …) are left out of the file.

| Key | Meaning |
|-----|---------|
| `formatVersion` | `1`. New optional keys may be added without a version change. A breaking change increases the version. |
| `id` | Run id (UUID). |
| `scheduleID` | The schedule that started the run. Absent for Run All. |
| `trigger` | `schedule` (the timer), `manual` (Run Now in Schedules) or `runAll` (Run All on a `# @scenario` file). |
| `file` | The `.http` file, relative to the folder. |
| `environment` | The environment name. Absent when there is none. |
| `startedAt`, `duration` | Start time (ISO-8601, UTC) and wall-clock duration in seconds. |
| `passed` | `true` when every request ran and every request succeeded: no transport error, no script error, every test passed. |
| `steps`, `passedSteps` | The number of requests in the file, and how many of them passed. |
| `failedStep`, `failedStepIndex` | Title and 0-based index of the first request that failed. |
| `status` | HTTP status of the failed request, if it got a response. |
| `message` | Why the run failed: the transport error, the script error or the failed tests. It can also say that the run stopped after N of M requests. |
| `excerpt` | The start of the failed response body, at most 300 characters, masked. |
| `stepResults[]` | One entry for each request that was sent, in order. A looped request has one entry per iteration, with an `iteration` key. Each entry has `index`, `name`, `method`, `status`, `passed`, `duration` (response time in seconds), `failedTests`, `error`, and an `excerpt` of at most 160 characters (300 for a failed step). |

## Masking

Excerpts, messages and step names are masked before they are written. Each match is replaced
with `••••••`. Teapot masks:

- the run's known secrets: Keychain values, private env values and OAuth tokens. This is the same
  `Redactor` that masks History and Console;
- JSON values of secret-looking keys, such as `token`, `password`, `secret`, `apiKey` or `pin`;
- JWTs;
- `Bearer` and `Basic` credentials;
- `Cookie` and `Set-Cookie` values;
- CSRF `<meta>` tags and secret hidden `<input>` values.

Masking is a heuristic. Identifiers such as order ids, emails and other response data stay
readable.

## Never commit it

Run files are local results and may contain personal data from responses. The Source Control
window lists `.teapot/runs/` files under **Excluded**, like private env files, and offers to
add `.teapot/runs/` to `.gitignore`.

When no file can be written to the folder (for example, a read-only folder), the run is kept in
Application Support instead. Schedules themselves are always stored in Application Support.
