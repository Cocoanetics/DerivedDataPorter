#!/usr/bin/env python3
"""Starts sourcekit-lsp for a package, waits for background indexing, and asks for references.

usage: lsp-probe.py <package-dir> <relative-source-file> <line> <column>
"""
import json, os, subprocess, sys, time

root = os.path.realpath(sys.argv[1])
source = os.path.join(root, sys.argv[2])
line, column = int(sys.argv[3]), int(sys.argv[4])

server = subprocess.Popen(["xcrun", "sourcekit-lsp"], cwd=root, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
next_id = 0

def send(method, params, notify=False):
    global next_id
    message = {"jsonrpc": "2.0", "method": method, "params": params}
    if not notify:
        next_id += 1
        message["id"] = next_id
    body = json.dumps(message).encode()
    server.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    server.stdin.flush()
    return next_id

def read():
    length = 0
    while True:
        header = server.stdout.readline().strip()
        if not header:
            break
        if header.lower().startswith(b"content-length:"):
            length = int(header.split(b":")[1])
    return json.loads(server.stdout.read(length))

def request(method, params):
    wanted = send(method, params)
    while True:
        message = read()
        if message.get("id") == wanted and "method" not in message:
            return message
        if "id" in message and "method" in message:  # server-to-client request
            body = json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": None}).encode()
            server.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
            server.stdin.flush()

start = time.time()
uri = "file://" + root
request("initialize", {
    "processId": os.getpid(), "rootUri": uri,
    "workspaceFolders": [{"uri": uri, "name": os.path.basename(root)}],
    "capabilities": {"experimental": {"workspace/synchronize": True}},
    "initializationOptions": {"backgroundIndexing": True},
})
send("initialized", {}, notify=True)
send("textDocument/didOpen", {"textDocument": {
    "uri": "file://" + source, "languageId": "swift", "version": 1, "text": open(source).read()}}, notify=True)
reply = request("workspace/synchronize", {"index": True})
if "error" in reply:
    reply = request("workspace/_pollIndex", {})
indexed = time.time()
# The index database is loaded from the store in the background, so ask until it answers.
for attempt in range(15):
    references = request("textDocument/references", {
        "textDocument": {"uri": "file://" + source},
        "position": {"line": line, "character": column},
        "context": {"includeDeclaration": True}})
    if references.get("result"):
        break
    time.sleep(0.1)
answered = time.time()
print("index ready after %.2f s%s" % (indexed - start, "  (%s)" % reply["error"]["message"] if "error" in reply else ""))
print("references answered after %.2f s" % (answered - start))
for location in references.get("result") or []:
    print("  reference:", location["uri"].replace("file://", ""), "line", location["range"]["start"]["line"] + 1)
symbols = request("workspace/symbol", {"query": "greeting"}).get("result") or []
print("workspace symbols for 'greeting':", [s["name"] for s in symbols])
hover = request("textDocument/hover", {"textDocument": {"uri": "file://" + source}, "position": {"line": line, "character": column}})
print("hover:", "ok" if hover.get("result") else hover.get("error", "empty"))
request("shutdown", None)
send("exit", None, notify=True)
