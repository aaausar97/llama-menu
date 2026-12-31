#!/usr/bin/env python3
"""Check main-push provenance and, only when explicitly opted in, create a draft."""

import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

from release_package import bundle, git, notes, sha256, validate

OWNER = 'aaausar97'
REPO = f'{OWNER}/llama-menu'
ROOT = f'/repos/{REPO}'
API = 'https://api.github.com'
UPLOADS = 'https://uploads.github.com'
PUSH = '.github/workflows/main-push.yml'
REF = 'refs/heads/main'
PAGE_SIZE = 100
MAX_PAGES = 100
MAX_JSON = 32 * 1024 * 1024


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def unique_fields(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError('duplicate API JSON field')
        result[key] = value
    return result


def ident(value):
    if type(value) is not int or value <= 0:
        raise ValueError('invalid API identifier or sequence number')
    return value


def record(value):
    if not isinstance(value, dict):
        raise ValueError('expected an API object')
    return value


def header_values(headers, name):
    if hasattr(headers, 'get_all'):
        return headers.get_all(name) or []
    return [headers[name]] if name in headers else []


def check_content_length(headers, size):
    lengths = header_values(headers, 'Content-Length')
    if lengths:
        value = lengths[0].strip(' \t')
        if (len(lengths) != 1 or not re.fullmatch(r'[0-9]+', value)
                or (value.lstrip('0') or '0') != str(size)
                or header_values(headers, 'Transfer-Encoding')):
            raise ValueError('invalid or incomplete API Content-Length')


class Api:
    def __init__(self, token, open_request=None):
        if not token:
            raise ValueError('missing GitHub token')
        self.token = token
        self.open = open_request or build_opener(ProxyHandler({}), NoRedirect()).open

    def request(self, path, *, accept='application/vnd.github+json', payload=None, file=None):
        headers = {'Authorization': f'Bearer {self.token}', 'Accept': accept,
                   'X-GitHub-Api-Version': '2022-11-28'}
        host, body = API, None
        if payload is not None:
            body = json.dumps(payload).encode()
            headers['Content-Type'] = 'application/json'
        elif file is not None:
            host, body = UPLOADS, file
            headers.update({'Content-Type': 'application/octet-stream',
                            'Content-Length': str(os.fstat(file.fileno()).st_size)})
        return Request(host + path, data=body, headers=headers)

    def json(self, path, *, payload=None, file=None):
        expected = 201 if payload is not None or file is not None else 200
        try:
            with self.open(self.request(path, payload=payload, file=file), timeout=60) as reply:
                if reply.status != expected:
                    raise ValueError(f'unexpected API status {reply.status} on {path}')
                data = reply.read(MAX_JSON + 1)
                if len(data) > MAX_JSON:
                    raise ValueError('API response exceeds size limit')
                check_content_length(reply.headers, len(data))
                links = header_values(reply.headers, 'Link')
                link = ', '.join(links) if links else None
        except HTTPError as error:
            error.close()
            raise ValueError(f'API HTTP {error.code} on {path}') from None
        try:
            return json.loads(data, object_pairs_hook=unique_fields), link
        except (json.JSONDecodeError, UnicodeError):
            raise ValueError(f'invalid API JSON on {path}') from None

    def single(self, path, **kwargs):
        value, link = self.json(path, **kwargs)
        if link is not None:
            raise ValueError('unexpected API pagination')
        return value

    def pages(self, path, *, alias, params=None, key=None):
        params = {'per_page': str(PAGE_SIZE), **(params or {})}
        seen, total, known_last = set(), None, None
        for page in range(1, MAX_PAGES + 1):
            query = urlencode({**params, 'page': page})
            items, link = self.json(f'{path}?{query}')
            if key:
                envelope = record(items)
                count = envelope.get('total_count')
                if type(count) is not int or count < 0 or (total is not None and count != total):
                    raise ValueError('invalid or changing API total_count')
                total = count
                items = envelope.get(key)
            if not isinstance(items, list) or len(items) > PAGE_SIZE:
                raise ValueError('malformed API page')
            links = page_links(link, {path, alias}, params, page)
            if 'last' in links:
                if known_last is not None and known_last != links['last']:
                    raise ValueError('changing last page')
                known_last = links['last']
            more = 'next' in links
            if ((known_last is not None and (page > known_last or more != (page < known_last)))
                    or (more and len(items) != PAGE_SIZE)
                    or (page > 1 and not items)
                    or (total is not None and (len(seen) + len(items) > total
                                              or more != (len(seen) + len(items) < total)))
                    or (not more and len(items) == PAGE_SIZE and total is None and known_last is None)):
                raise ValueError('incomplete or inconsistent API pagination')
            for item in items:
                item = record(item)
                item_id = ident(item.get('id'))
                if item_id in seen:
                    raise ValueError('duplicate item across API pages')
                seen.add(item_id)
                yield item
            if not more:
                return
        raise ValueError('API pagination exceeded limit')

    def asset_hash(self, asset_id, size):
        path = f'{ROOT}/releases/assets/{asset_id}'
        try:
            reply = self.open(self.request(path, accept='application/octet-stream'), timeout=60)
        except HTTPError as error:
            location = error.headers.get('Location') if error.code == 302 else None
            error.close()
            if not location:
                raise ValueError(f'asset download HTTP {error.code}') from None
            url = urlsplit(location)
            if (url.scheme != 'https' or url.netloc not in {'release-assets.githubusercontent.com',
                                                            'objects.githubusercontent.com'}
                    or not url.path.startswith('/') or url.fragment):
                raise ValueError('unsafe release asset redirect') from None
            try:
                reply = self.open(Request(location), timeout=60)  # never forward the token
            except (HTTPError, URLError) as error:
                if isinstance(error, HTTPError):
                    error.close()
                raise ValueError('release asset storage download failed') from None
        with reply:
            if reply.status != 200:
                raise ValueError('unexpected asset download status')
            check_content_length(reply.headers, size)
            digest = hashlib.sha256()
            remaining = size
            while remaining:
                chunk = reply.read(min(remaining, 1024 * 1024))
                if not chunk:
                    raise ValueError('asset download is shorter than expected')
                digest.update(chunk)
                remaining -= len(chunk)
            if reply.read(1):
                raise ValueError('asset download is longer than expected')
            return digest.hexdigest()


def page_links(header, paths, params, page):
    links = {}
    if header is None:
        return links
    for part in header.split(','):
        match = re.fullmatch(r'\s*<([^<>\s]+)>;\s*rel="(next|prev|first|last)"\s*', part)
        if not match or match[2] in links:
            raise ValueError('invalid API pagination Link')
        url = urlsplit(match[1])
        query = parse_qs(url.query, keep_blank_values=True, strict_parsing=True)
        target = query.pop('page', [])
        if (url.scheme != 'https' or url.netloc != 'api.github.com' or url.path not in paths
                or url.fragment or query != {k: [v] for k, v in params.items()}
                or len(target) != 1 or not re.fullmatch(r'[1-9][0-9]{0,5}', target[0])):
            raise ValueError('unexpected API pagination target')
        number = int(target[0])
        rel = match[2]
        fixed = {'next': page + 1, 'prev': page - 1, 'first': 1}
        if number != fixed.get(rel, number) or (rel == 'last' and number < page):
            raise ValueError('inconsistent API pagination sequence')
        links[rel] = number
    return links


def gate(api, env, version, sha):
    validate(version, sha)
    expected = {'GITHUB_REPOSITORY': REPO, 'GITHUB_ACTOR': OWNER,
                'GITHUB_TRIGGERING_ACTOR': OWNER, 'GITHUB_REF': REF,
                'GITHUB_EVENT_NAME': 'workflow_dispatch', 'GITHUB_SHA': sha,
                'GITHUB_WORKFLOW_SHA': sha,
                'GITHUB_WORKFLOW_REF': f'{REPO}/.github/workflows/release.yml@{REF}'}
    for key, value in expected.items():
        if env.get(key) != value:
            raise ValueError(f'unapproved dispatch context: {key}')
    repository = record(api.single(ROOT))
    repo_id = ident(repository.get('id'))
    if repository.get('full_name') != REPO:
        raise ValueError('unexpected API repository')
    workflow = record(api.single(f'{ROOT}/actions/workflows/main-push.yml'))
    workflow_id = ident(workflow.get('id'))
    if workflow.get('path') != PUSH or workflow.get('state') != 'active':
        raise ValueError('main push workflow is not active at the expected path')
    latest, numbers = None, set()
    for run in api.pages(f'{ROOT}/actions/workflows/{workflow_id}/runs',
                         alias=f'/repositories/{repo_id}/actions/workflows/{workflow_id}/runs',
                         params={'branch': 'main', 'event': 'push', 'head_sha': sha}, key='workflow_runs'):
        for kind in ('repository', 'head_repository'):
            which = record(run.get(kind))
            if which.get('full_name') != REPO or ident(which.get('id')) != repo_id:
                raise ValueError('main push run has an unexpected repository')
        if (run.get('path') not in (PUSH, f'{PUSH}@{REF}')
                or ident(run.get('workflow_id')) != workflow_id or run.get('event') != 'push'
                or run.get('head_sha') != sha or run.get('head_branch') != 'main'):
            raise ValueError('run does not match the exact main push workflow and SHA')
        if (not isinstance(run.get('status'), str) or 'conclusion' not in run
                or (run['conclusion'] is not None and not isinstance(run['conclusion'], str))):
            raise ValueError('malformed main push run state')
        ident(run.get('run_attempt'))
        number = ident(run.get('run_number'))
        if number in numbers:
            raise ValueError('duplicate main push run number')
        numbers.add(number)
        if latest is None or number > latest['run_number']:
            latest = run
    if latest is None or latest.get('status') != 'completed' or latest.get('conclusion') != 'success':
        raise ValueError('latest exact main push run has not succeeded')
    main = record(api.single(f'{ROOT}/git/ref/heads/main'))
    target = record(main.get('object'))
    if main.get('ref') != REF or target.get('type') != 'commit' or target.get('sha') != sha:
        raise ValueError('approved SHA is no longer current main')
    return latest['id']


def no_tag(api, version):
    # Matching refs returns 200 and [] on absence. An HTTP 404 is not proof.
    if api.single(f'{ROOT}/git/matching-refs/tags/{version}') != []:
        raise ValueError('existing tag or ambiguous tag prefix')


def find_draft(api, version, payload):
    repo = record(api.single(ROOT))
    repo_id = ident(repo.get('id'))
    if repo.get('full_name') != REPO:
        raise ValueError('unexpected API repository')
    match = None
    for release in api.pages(f'{ROOT}/releases', alias=f'/repositories/{repo_id}/releases'):
        tag, name = release.get('tag_name'), release.get('name')
        if (not isinstance(tag, str) or not tag or 'name' not in release
                or (name is not None and not isinstance(name, str))
                or type(release.get('draft')) is not bool):
            raise ValueError('malformed release inventory')
        if tag == version or name == payload['name']:
            if match is not None:
                raise ValueError('release collision: multiple entries for this version')
            match = release
    if match is not None:
        check_draft(match, payload)
    return repo_id, match


def check_draft(release, payload):
    release = record(release)
    if (release.get('draft') is not True or release.get('prerelease') is not False
            or any(release.get(key) != payload[key] for key in ('tag_name', 'name', 'body', 'target_commitish'))):
        raise ValueError('existing release is not the exact managed draft')
    return ident(release.get('id'))


def asset(api_asset, name, path, digest):
    item = record(api_asset)
    if (item.get('name') != name or item.get('state') != 'uploaded'
            or type(item.get('size')) is not int or item['size'] != path.stat().st_size
            or (item.get('digest') is not None and item['digest'] != f'sha256:{digest}')):
        raise ValueError(f'invalid remote asset metadata: {name}')
    return ident(item.get('id'))


def inventory(api, repo_id, release_id, paths, hashes):
    assets = {}
    suffix = f'/releases/{release_id}/assets'
    for item in api.pages(ROOT + suffix, alias=f'/repositories/{repo_id}{suffix}'):
        name = item.get('name')
        if not isinstance(name, str) or name not in paths or name in assets:
            raise ValueError('unexpected or duplicate asset in draft')
        assets[name] = asset(item, name, paths[name], hashes[name])
    return assets


def write_draft(api, env, version, sha, directory, digest):
    paths, hashes = bundle(directory, version, sha, digest)
    gate(api, env, version, sha)
    managed = notes(version, sha) + f'\n<!-- llama-menu managed draft; manifest-sha256:{digest} -->\n'
    payload = {'tag_name': version, 'name': f'llama-menu {version}', 'target_commitish': sha,
               'body': managed, 'draft': True, 'prerelease': False, 'make_latest': 'false'}
    no_tag(api, version)
    repo_id, existing = find_draft(api, version, payload)
    if existing is None:
        gate(api, env, version, sha)
        created = api.single(f'{ROOT}/releases', payload=payload)
        release_id = check_draft(created, payload)
        print(f'Created draft ID {release_id}; inspect it if the run stops.', flush=True)
    else:
        release_id = existing['id']

    def snapshot():
        no_tag(api, version)
        current_repo, current = find_draft(api, version, payload)
        if current_repo != repo_id or current is None or current['id'] != release_id:
            raise ValueError('managed draft disappeared or changed ID')
        details = api.single(f'{ROOT}/releases/{release_id}')
        if check_draft(details, payload) != release_id:
            raise ValueError('draft response ID does not match')
        return inventory(api, repo_id, release_id, paths, hashes)

    def verify_hash(name, asset_id):
        if api.asset_hash(asset_id, paths[name].stat().st_size) != hashes[name]:
            raise ValueError(f'remote asset hash mismatch: {name}')

    expected = {}
    if existing is None:
        for name, path in paths.items():
            if snapshot() != expected:
                raise ValueError('asset inventory changed unexpectedly')
            gate(api, env, version, sha)
            query = urlencode({'name': name})
            with path.open('rb') as stream:
                uploaded = api.single(f'{ROOT}/releases/{release_id}/assets?{query}', file=stream)
            expected[name] = asset(uploaded, name, path, hashes[name])
            verify_hash(name, expected[name])
    actual = snapshot()
    if actual.keys() != paths.keys() or (existing is None and actual != expected):
        raise ValueError('draft does not contain the exact complete asset set')
    if existing is not None:
        for name, asset_id in actual.items():
            verify_hash(name, asset_id)
    return release_id, existing is None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('gate', 'summary', 'write'))
    parser.add_argument('version')
    parser.add_argument('sha')
    parser.add_argument('--bundle', type=Path)
    parser.add_argument('--digest')
    args = parser.parse_args()
    env = os.environ
    try:
        validate(args.version, args.sha)
        if git(Path(__file__).resolve().parents[1], 'rev-parse', 'HEAD').decode().strip() != args.sha:
            raise ValueError('checkout does not match approved SHA')
        if args.command == 'summary':
            if args.bundle is None:
                raise ValueError('summary requires a bundle')
            manifest = args.bundle / 'SHA256SUMS'
            digest = sha256(manifest)
            bundle(args.bundle, args.version, args.sha, digest)
            with open(env['GITHUB_STEP_SUMMARY'], 'a', encoding='utf-8') as summary:
                print(notes(args.version, args.sha), '\n```text', manifest.read_text(encoding='ascii'),
                      f'{digest}  SHA256SUMS', '```', sep='\n', file=summary)
            with open(env['GITHUB_OUTPUT'], 'a', encoding='ascii') as output:
                print(f'digest={digest}', file=output)
        else:
            api = Api(env.get('GH_TOKEN'))
            if args.command == 'gate':
                print(f'Approved exact main push run: {gate(api, env, args.version, args.sha)}')
            else:
                if env.get('DRAFT_OPT_IN') != 'true' or args.bundle is None or not args.digest:
                    raise ValueError('draft writes require explicit opt-in and a bound bundle')
                release_id, created = write_draft(api, env, args.version, args.sha, args.bundle, args.digest)
                print(f'Draft {release_id}: {"created and verified" if created else "verified, no changes"}')
    except (KeyError, ValueError, OSError, subprocess.CalledProcessError, http.client.HTTPException) as error:
        print(f'Release stopped: {error}', file=sys.stderr)
        if args.command == 'write':
            print('Inspect the draft/tag inventory before any rerun; no recovery writes attempted.', file=sys.stderr)
        raise SystemExit(1) from None


if __name__ == '__main__':
    main()
