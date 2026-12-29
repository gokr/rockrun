## Rockrun homepage server.
##
## Serves the static site tree (`website/`, baked into the image as
## `/app/public`) and answers `/healthz`. The pages are plain files on
## purpose: the server exists so that server-side features for the homepage
## (newsletter signup, build counters, release feed) can be added next to
## them, the same way ktd2 serves www.krampe.se from a small Go program and
## tankfeudserver serves api.tankfeud.com from MummyX.
##
## Environment:
##   PORT        port to listen on (default 8080)
##   HOST        address to bind (default 0.0.0.0; the container needs all
##               interfaces because Caddy reaches it via host.docker.internal)
##   STATIC_DIR  directory holding index.html and its assets (default public)

import std/[net, os, strutils]
import mummy, mummy/routers

const
  DefaultPort = 8080
  HealthPath = "/healthz"
  HealthBody = """{"status":"ok"}"""

type
  Config = object
    port: Port
    host: string
    staticDir: string

proc env(key, fallback: string): string =
  ## Environment value, or `fallback` when the variable is unset or empty.
  let value = getEnv(key)
  if value.len > 0:
    value
  else:
    fallback

proc loadConfig(): Config =
  ## Read the settings from the environment.
  let port =
    try:
      parseInt(env("PORT", $DefaultPort))
    except ValueError:
      echo "invalid PORT: ", getEnv("PORT")
      quit(1)
  Config(
    port: Port(port),
    host: env("HOST", "0.0.0.0"),
    staticDir: env("STATIC_DIR", "public"),
  )

proc securityHeaders(): HttpHeaders =
  ## The same hardening ktd2 sends. HSTS is added by Caddy, not here, because
  ## this container only ever speaks plain HTTP behind the proxy.
  result["X-Content-Type-Options"] = "nosniff"
  result["X-Frame-Options"] = "DENY"
  result["Referrer-Policy"] = "strict-origin-when-cross-origin"

proc contentType(path: string): string =
  ## Content type for a site file. A table rather than std/mimetypes because
  ## the assets are a known, small set (.webp and .ogg are often missing from
  ## the system map) and a deterministic answer is easier to test.
  case path.splitFile.ext.toLowerAscii()
  of ".html", ".htm": "text/html; charset=utf-8"
  of ".css": "text/css; charset=utf-8"
  of ".js", ".mjs": "text/javascript; charset=utf-8"
  of ".json": "application/json; charset=utf-8"
  of ".txt": "text/plain; charset=utf-8"
  of ".png": "image/png"
  of ".jpg", ".jpeg": "image/jpeg"
  of ".webp": "image/webp"
  of ".svg": "image/svg+xml"
  of ".ico": "image/x-icon"
  of ".ttf": "font/ttf"
  of ".woff2": "font/woff2"
  of ".ogg": "audio/ogg"
  of ".mp3": "audio/mpeg"
  else: "application/octet-stream"

proc resolveStatic(root, requestPath: string): string =
  ## Absolute path of the file a request path maps to, or "" when the path is
  ## unsafe or there is no such file. Dot segments are refused outright: the
  ## site never needs to dereference `..`, and rejecting the request is easier
  ## to audit than canonicalising it.
  if requestPath.len == 0 or requestPath[0] != '/':
    return ""
  for segment in requestPath.split('/'):
    if segment == ".." or segment == "." or '\0' in segment:
      return ""
  var rel = requestPath
  if rel[^1] == '/':
    rel.add "index.html"
  let candidate = normalizedPath(root / rel[1 .. ^1])
  if candidate != root and not candidate.startsWith(root & DirSep):
    return ""
  if not fileExists(candidate):
    return ""
  candidate

proc staticHandler(root: string): RequestHandler =
  ## Handler for `/**`: serve a file from `root`, or 404.
  let rootAbs = absolutePath(root)
  result = proc(request: Request) {.gcsafe.} =
    # /api/ is reserved for the server-side features this server exists for;
    # it must never resolve to a file in the static tree.
    if request.path.startsWith("/api/"):
      request.respond(404, securityHeaders(), "Not found")
      return
    let path = resolveStatic(rootAbs, request.path)
    if path.len == 0:
      request.respond(404, securityHeaders(), "Not found")
      return
    var headers = securityHeaders()
    headers["Content-Type"] = contentType(path)
    # Pages change on deploy; assets carry no content hash, so a short cache
    # instead of `immutable`.
    if path.endsWith(".html"):
      headers["Cache-Control"] = "no-cache"
    else:
      headers["Cache-Control"] = "public, max-age=3600"
    if request.httpMethod == "HEAD":
      headers["Content-Length"] = $getFileSize(path)
      request.respond(200, headers)
      return
    var body: string
    try:
      body = readFile(path)
    except CatchableError as e:
      echo "read ", path, ": ", e.msg
      request.respond(500, securityHeaders(), "Internal error")
      return
    request.respond(200, headers, body)

proc healthHandler(request: Request) {.gcsafe.} =
  ## Liveness probe for the container healthcheck and the deploy script.
  var headers = securityHeaders()
  headers["Content-Type"] = "application/json; charset=utf-8"
  headers["Cache-Control"] = "no-store"
  if request.httpMethod == "HEAD":
    headers["Content-Length"] = $HealthBody.len
    request.respond(200, headers)
    return
  request.respond(200, headers, HealthBody)

proc runHealthcheck(): int =
  ## Ask our own `/healthz` over a plain socket. This is what `--healthcheck`
  ## runs inside the container: the runtime image has no curl, and a real
  ## request catches a wedged process, not just a missing binary.
  let cfg = loadConfig()
  let client = newSocket()
  try:
    client.connect("127.0.0.1", cfg.port)
    client.send("GET " & HealthPath & " HTTP/1.0\r\nHost: localhost\r\n\r\n")
    let statusLine = client.recvLine()
    # Mummy sends the status line without a reason phrase ("HTTP/1.1 200"),
    # so compare the code token instead of looking for " 200 ".
    let code = if statusLine.len > 0: statusLine.split(' ')[^1] else: ""
    if code == "200":
      0
    else:
      echo "healthcheck got: ", statusLine
      1
  except CatchableError as e:
    echo "healthcheck failed: ", e.msg
    1
  finally:
    client.close()

proc main() =
  ## Parse argv, then serve until killed.
  if paramCount() >= 1 and paramStr(1) == "--healthcheck":
    quit(runHealthcheck())
  let cfg = loadConfig()
  if not fileExists(cfg.staticDir / "index.html"):
    echo "static site not found in ", absolutePath(cfg.staticDir)
    quit(1)

  var router: Router
  router.get(HealthPath, healthHandler)
  router.head(HealthPath, healthHandler)
  let serveStatic = staticHandler(cfg.staticDir)
  router.get("/**", serveStatic)
  router.head("/**", serveStatic)

  let server = newServer(router.toHandler())
  echo "serving ", absolutePath(cfg.staticDir), " on ", cfg.host, ":", cfg.port
  server.serve(cfg.port, cfg.host)

when isMainModule:
  main()
