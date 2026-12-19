# Find OpenAPI

**Collections ▸ + ▸ Find OpenAPI…** (or **File ▸ Find OpenAPI…**) takes any address of an API and looks for its OpenAPI description. That address can be a docs page, the API's base URL or the spec itself.

## What it checks

1. **The address itself.** JSON or YAML with a top-level `openapi` or `swagger` key is the spec, and the search stops there.
2. **A docs page.** An HTML answer is scanned for:
   - Swagger UI, Redoc, Scalar, Stoplight Elements and RapiDoc configurations;
   - `<link rel="alternate">` and `<link rel="service-desc">`;
   - links that look like specs.

   Scripts that configure Swagger UI (`swagger-initializer.js`) and Swagger UI config files are fetched and scanned too. A `Link: <…>; rel="service-desc"` response header also counts.
3. **The usual places.** These are checked only when steps 1 and 2 found nothing:
   - next to the page: `openapi.json`, `openapi.yaml`, `swagger.json`, `v3/api-docs`;
   - on the host: `/openapi.json`, `/openapi.yaml`, `/v3/api-docs`, `/swagger.json`, `/.well-known/api-catalog`, `/api-docs`, `/v2/api-docs`, `/swagger/v1/swagger.json`, `/api/openapi.json`, `/docs/openapi.json`, `/.well-known/openapi.json`, `/v3/api-docs.yaml`, `/apis.json`.

4. **Spec directories.** The host, or a parent domain (`api.example.com` → `example.com`), is looked up in [APIs.guru](https://apis.guru) and then in the [Teapot catalog](https://github.com/sagan-dev/teapot-catalog), which adds APIs that APIs.guru lacks in the same `list.json` format. Each list is downloaded at most once a day; only the matching specs are fetched.

Every candidate goes through the same parser as the Collections section, so Swagger 2.0 is converted to OpenAPI 3.0 on the way. A spec found at several addresses, or as identical content, is listed once, with "also at …".

The list under **Checked** shows each request as it goes: the status, a redirect, "spec: …", or why it was not a spec.

## Limits

- Only `GET` requests, at most 25, four at a time, 10 seconds each. **Stop** cancels the rest.
- Only the host you entered, plus hosts that a fetched page or config names explicitly (a docs page that loads its spec from a CDN, for example). Nothing else is crawled.
- Redirects are followed by the search itself, up to 5 per address.
- **Send a header** is for protected docs. The header (for example `Authorization: Bearer {{token}}`, with `{{variables}}` resolved from the current environment) is sent **only to the host you entered**: not after a redirect to another host, and not to a CDN. It is off by default.
- Nothing is saved until you choose to.

## What to do with a result

- **Add by URL:** the spec stays remote. It is listed in `.teapot/collections.json` and fetched again when the folder opens (with ETag / Last-Modified, so an unchanged spec is not downloaded twice).
- **Save to Folder:** the spec is written into the opened folder as `<title>.openapi.json` (or `.yaml`, or `.swagger.*` for Swagger 2.0), so it is committed with your requests. An existing file is never overwritten: `-2`, `-3`, … is added to the name.

Either way, the collection shows up under Collections right away.

## Related

- **New API…** sets up a new API in the folder:
  - a `.http` file with a first request;
  - environments with a URL variable;
  - authentication, with its secrets in the private env file or the Keychain;
  - optionally, an empty OpenAPI spec whose servers are the environments.

  The sheet lists each file it creates or changes before you confirm.
- **Add Operation…** (context menu of a collection that is a spec file in the folder):
  - adds a method + path, with an optional summary, tag and JSON request/response examples;
  - schemas are inferred from the examples;
  - the rest of the file is kept as it is.
