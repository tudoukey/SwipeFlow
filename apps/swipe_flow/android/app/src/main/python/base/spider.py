"""Base class for TVBox type-3 Python spiders.

Site scripts from the user's own subscription config do
``from base.spider import Spider`` and subclass it, overriding
init/homeContent/categoryContent/detailContent/searchContent/
playerContent and returning the same dict shape CMS/T4 sites
return as JSON. This module is a self-written host implementation
of that public surface (the FongMi/TV approach): request helpers
over requests, a per-site JSON cache, and small text helpers.
"""

import json
import os
import re
import threading

import requests
import urllib3
from urllib.parse import urlencode

urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

UA = (
    "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"
)

# Set by the host before a spider is created: {"dir": filesDir}.
HOST = {"dir": ""}

_cache_lock = threading.Lock()


def _cache_path():
    base = HOST.get("dir") or os.environ.get("HOME", ".")
    return os.path.join(base, "tvbox_py_cache.json")


def _cache_read():
    try:
        with open(_cache_path(), "r", encoding="utf-8") as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _cache_write(data):
    try:
        path = _cache_path()
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(data, fh, ensure_ascii=False)
        os.replace(tmp, path)
    except Exception:
        pass


class Spider:
    """Default spider: every entry point returns an empty result."""

    def __init__(self):
        self.siteKey = ""
        self.extend = ""
        self._session = None

    # ------------------------------------------------------ lifecycle

    def init(self, extend=""):
        self.extend = extend or ""

    def getName(self):
        return self.siteKey

    def destroy(self):
        pass

    # ----------------------------------------------------- entry points

    def homeContent(self, filter):
        return {}

    def homeVideoContent(self):
        return {}

    def categoryContent(self, tid, pg, filter, extend):
        return {}

    def detailContent(self, ids):
        return {}

    def searchContent(self, key, quick, pg="1"):
        return {}

    def playerContent(self, flag, id, vipFlags):
        return {}

    def liveContent(self, url):
        return ""

    def localProxy(self, param):
        return [404, "text/plain", "", {}]

    def proxy(self, params):
        # Older TVBox PY spiders override localProxy; newer ones override
        # proxy directly. Route the new entry to the old one by default.
        return self.localProxy(params)

    def isVideoFormat(self, url):
        return bool(re.search(r"\.(m3u8|mp4|flv|mkv|avi|mov|ts)(\?|$)", url or "", re.I))

    def manualVideoCheck(self):
        return False

    def getDependence(self, dependence):
        return []

    # ---------------------------------------------------------- network

    def _get_session(self):
        if self._session is None:
            self._session = requests.Session()
        return self._session

    def fetch(self, url, headers=None, cookies=None, verify=False,
              stream=False, allow_redirects=True, timeout=15):
        hdrs = {"User-Agent": UA}
        if headers:
            hdrs.update(headers)
        return self._get_session().get(
            url, headers=hdrs, cookies=cookies, verify=verify,
            stream=stream, allow_redirects=allow_redirects, timeout=timeout,
        )

    def post(self, url, data=None, json=None, headers=None, cookies=None,
             verify=False, allow_redirects=True, timeout=15):
        hdrs = {"User-Agent": UA}
        if headers:
            hdrs.update(headers)
        return self._get_session().post(
            url, data=data, json=json, headers=hdrs, cookies=cookies,
            verify=verify, allow_redirects=allow_redirects, timeout=timeout,
        )

    # ------------------------------------------------------------ cache

    def _cache_key(self, key):
        return "%s|%s" % (self.siteKey, key)

    def getCache(self, key):
        with _cache_lock:
            return _cache_read().get(self._cache_key(key), "")

    def setCache(self, key, value):
        with _cache_lock:
            data = _cache_read()
            data[self._cache_key(key)] = value
            _cache_write(data)

    def delCache(self, key):
        with _cache_lock:
            data = _cache_read()
            data.pop(self._cache_key(key), None)
            _cache_write(data)

    # ------------------------------------------------------------ misc

    def proxyUrl(self, params=None, local=True):
        params = {} if params is None else params
        if not isinstance(params, dict):
            raise TypeError("Proxy parameters require a dict with string keys and values")
        if not isinstance(local, bool):
            raise TypeError("Proxy local flag requires a boolean")
        clean = {}
        for key, value in params.items():
            if not isinstance(key, str) or not isinstance(value, str):
                raise TypeError("Proxy parameters require a dict with string keys and values")
            if key in ("do", "siteKey"):
                raise ValueError("Reserved proxy parameter")
            clean[key] = value
        host = HOST.get("proxy_url")
        if callable(host):
            return host(clean, bool(local))
        from com.github.catvod import Proxy
        url = str(Proxy.getUrl(bool(local)))
        query = urlencode({"do": "py", "siteKey": self.siteKey, **clean})
        return url + "?" + query

    def getProxyUrl(self, local=True, params=None):
        return self.proxyUrl(params or {}, bool(local))

    def log(self, msg):
        print("[tvbox-py] %s" % (msg,))

    def html(self, content):
        from lxml import etree

        if isinstance(content, str):
            content = content.encode("utf-8", "ignore")
        return etree.HTML(content)

    def regStr(self, reg, src, group=1):
        match = re.search(reg, src or "", re.S)
        if not match:
            return ""
        try:
            return match.group(group)
        except Exception:
            return ""

    def cleanText(self, text):
        return re.sub(r"<[^>]+>", "", text or "").strip()
