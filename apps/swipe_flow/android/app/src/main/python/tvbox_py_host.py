"""Host bridge for TVBox type-3 Python spiders.

The Kotlin side downloads the site script from the user's own
subscription config and hands its source here. The script is
executed in a fresh module namespace, its Spider subclass is
instantiated and initialised with the site ext, and each action
(home/category/detail/search/play) is dispatched to the matching
spider method, returning the same JSON text JAR/JS spiders return.
"""

import json
import types

from base import spider as base_spider


def create_spider(source, ext, site_key, files_dir):
    base_spider.HOST["dir"] = files_dir or ""
    module = types.ModuleType("tvbox_py_site_" + _safe(site_key))
    module.__dict__["__name__"] = module.__name__
    code = compile(source, "<tvbox-py:%s>" % site_key, "exec")
    exec(code, module.__dict__)
    cls = _find_spider_class(module)
    if cls is None:
        raise RuntimeError("PY 脚本里没有 Spider 类，可能与本机不兼容")
    instance = cls()
    instance.siteKey = site_key
    instance.init(ext or "")
    return instance


def dispatch(instance, action, args_json):
    args = json.loads(args_json or "{}")
    if action == "home":
        result = instance.homeContent(True)
        if _empty_list(result):
            try:
                video = instance.homeVideoContent()
            except Exception:
                video = None
            if isinstance(result, dict) and isinstance(video, dict) and video.get("list"):
                result = dict(result)
                result["list"] = video["list"]
    elif action == "homeVideo":
        result = instance.homeVideoContent()
    elif action == "category":
        extend = {}
        raw = args.get("ext") or ""
        if raw:
            try:
                parsed = json.loads(raw)
                if isinstance(parsed, dict):
                    extend = {str(k): str(v) for k, v in parsed.items()}
            except Exception:
                extend = {}
        result = instance.categoryContent(
            args.get("tid", ""), args.get("pg", "1"), True, extend)
    elif action == "detail":
        result = instance.detailContent([args.get("ids", "")])
    elif action == "search":
        result = instance.searchContent(args.get("wd", ""), False, args.get("pg", "1"))
    elif action == "play":
        vip_flags = args.get("vipFlags") or []
        if not isinstance(vip_flags, list):
            vip_flags = [str(vip_flags)]
        result = instance.playerContent(
            args.get("flag", ""), args.get("id", ""), [str(flag) for flag in vip_flags])
    else:
        raise RuntimeError("unknown spider action " + action)
    if result is None:
        return ""
    if isinstance(result, str):
        return result
    return json.dumps(result, ensure_ascii=False)


def _empty_list(result):
    return isinstance(result, dict) and not result.get("list")


def _safe(text):
    return "".join(c if c.isalnum() or c == "_" else "_" for c in (text or "site"))


def _find_spider_class(module):
    candidates = []
    for value in vars(module).values():
        if not isinstance(value, type):
            continue
        if value is base_spider.Spider:
            continue
        if issubclass(value, base_spider.Spider):
            candidates.append(value)
    if not candidates:
        # Some scripts define a plain Spider class without importing
        # the base; accept it if it has the entry points.
        cls = vars(module).get("Spider")
        if isinstance(cls, type) and hasattr(cls, "homeContent"):
            return cls
        return None
    # Prefer the class literally named Spider (the usual shape).
    for cls in candidates:
        if cls.__name__ == "Spider":
            return cls
    return candidates[-1]
