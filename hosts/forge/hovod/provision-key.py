#!/usr/bin/env python3
"""Import the root-generated S3 key through Garage's loopback admin API.

Garage's CLI import puts its secret in argv. This script sends the key in an
HTTP body and the admin token in a header; neither is logged or passed in argv.
"""
import json
import os
import urllib.error
import urllib.request


def provision_key():
    body = json.dumps({
        'accessKeyId': os.environ['S3_ACCESS_KEY_ID'],
        'secretAccessKey': os.environ['S3_SECRET_ACCESS_KEY'],
        'name': 'hovod',
    }).encode()
    port = int(os.environ.get('HOVOD_ADMIN_PORT', '3903'))
    request = urllib.request.Request(
        f'http://127.0.0.1:{port}/v1/key/import', data=body, method='POST',
        headers={
            'Authorization': 'Bearer ' + os.environ['GARAGE_ADMIN_TOKEN'],
            'Content-Type': 'application/json',
        })
    # Ignore ambient proxy variables: provisioning must stay on loopback.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(request, timeout=30) as response:
            if response.status != 200:
                raise SystemExit('Garage key provisioning failed')
            response.read()
    except urllib.error.HTTPError as error:
        # Do not log request/response bodies or headers, including on failure.
        raise SystemExit(f'Garage key provisioning failed (HTTP {error.code})') from None
    except urllib.error.URLError:
        raise SystemExit('Garage key provisioning could not reach loopback admin API') from None


if __name__ == '__main__':
    provision_key()
