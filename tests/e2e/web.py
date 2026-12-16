"""The web services of the offline test, on port 8000 (standard library only).

- /gin/api/v1: GIN's API, as entrypoint.sh uses it. A repository is a bare repository
  /mirrors/gin/<owner>/<name>; creating one in templateflow initializes it.
- /previews/manifest.json: the intake previews' manifest, from /mirrors/web/manifest.json.
- /caller/update.yml: the sync workflow, from /mirrors/web/update.yml.

Each request is logged to /mirrors/web/requests.log.
"""

import json
import re
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MIRRORS = Path('/mirrors')
REPO = re.compile(r'^/gin/api/v1/repos/(?P<owner>[A-Za-z0-9_.-]+)/(?P<name>[A-Za-z0-9_.-]+)$')
FILES = {
    '/previews/manifest.json': MIRRORS / 'web' / 'manifest.json',
    '/caller/update.yml': MIRRORS / 'web' / 'update.yml',
}


class Handler(BaseHTTPRequestHandler):
    def _log(self, status):
        with open(MIRRORS / 'web' / 'requests.log', 'a') as f:
            f.write(f'{self.command} {self.path} {status}\n')

    def _send(self, status, body=b'', kind='application/json'):
        self._log(status)
        self.send_response(status)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _authorized(self):
        return self.headers.get('Authorization', '').startswith('token ')

    def do_GET(self):  # noqa: N802
        if self.path in FILES:
            path = FILES[self.path]
            if path.is_file():
                return self._send(200, path.read_bytes(), 'text/plain')
            return self._send(404)
        match = REPO.match(self.path)
        if match:
            if not self._authorized():
                return self._send(401)
            repo = MIRRORS / 'gin' / match['owner'] / match['name']
            if not repo.is_dir():
                return self._send(404, b'{"message": "Not Found"}')
            refs = subprocess.run(
                ['git', '--git-dir', str(repo), 'for-each-ref', 'refs/heads'],
                capture_output=True, check=True, text=True,
            ).stdout
            body = {'full_name': f'{match["owner"]}/{match["name"]}', 'empty': not refs.strip()}
            return self._send(200, json.dumps(body).encode())
        return self._send(404)

    def do_POST(self):  # noqa: N802
        if self.path != '/gin/api/v1/org/templateflow/repos':
            return self._send(404)
        if not self._authorized():
            return self._send(401)
        data = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))))
        name = data.get('name', '')
        repo = MIRRORS / 'gin' / 'templateflow' / name
        if not re.fullmatch(r'[A-Za-z0-9_.-]+', name) or repo.exists():
            return self._send(422, b'{"message": "repository already exists"}')
        subprocess.run(['git', 'init', '-q', '--bare', str(repo)], check=True)
        return self._send(201, json.dumps({'full_name': f'templateflow/{name}'}).encode())

    def log_message(self, *args):
        pass


ThreadingHTTPServer(('0.0.0.0', 8000), Handler).serve_forever()
