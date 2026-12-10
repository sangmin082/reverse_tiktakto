#!/usr/bin/env python3
"""App Store Connect에 스토어 정보·심사 메모를 채우고 상태를 보고한다.

- store/metadata.json의 이름·부제·설명·키워드·프로모션 텍스트를 한국어·영어(미국)로 넣는다.
- 지원·마케팅·개인정보 처리방침 URL을 넣는다.
- 심사 메모를 바꾸고, 처리가 끝난 최신 빌드를 버전에 연결한다.
- 스크린샷·가격·연령 등급처럼 웹에서 할 일은 상태만 보고한다.
- 심사 제출은 하지 않는다 (웹에서 '심사를 위해 제출').

환경 변수: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH, SUPPORT_URL, PRIVACY_URL, VIDEO_URL(선택), DRY_RUN(선택)
"""

import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

import jwt

API = "https://api.appstoreconnect.apple.com"
DRY_RUN = os.environ.get("DRY_RUN") == "true"
# 거절·준비 중 등 메타데이터를 고칠 수 있는 버전 상태
EDITABLE_STATES = {
    "PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED",
    "INVALID_BINARY", "WAITING_FOR_REVIEW",
}


def token():
    with open(os.environ["ASC_KEY_PATH"]) as f:
        key = f.read()
    now = int(time.time())
    return jwt.encode(
        {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1"},
        key,
        algorithm="ES256",
        headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"},
    )


def call(method, path, params=None, body=None, soft=False):
    url = API + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    if method != "GET" and DRY_RUN:
        print(f"  (dry run) {method} {path}")
        return {"data": {}}
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Bearer " + token())
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req) as res:
            raw = res.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")
        if soft:
            print(f"  (확인 실패: {method} {path} {e.code})")
            return None
        sys.exit(f"::error::App Store Connect API {method} {path} 실패 ({e.code}): {detail}")


def summary(text=""):
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a") as f:
            f.write(text + "\n")
    print(text)


def patch(kind, id_, attributes):
    call("PATCH", f"/v1/{kind}/{id_}", body={"data": {"type": kind, "id": id_, "attributes": attributes}})


def create(kind, attributes, relationships):
    return call("POST", f"/v1/{kind}", body={"data": {"type": kind, "attributes": attributes, "relationships": relationships}})


def editable_version(app_id, version_string):
    versions = call("GET", f"/v1/apps/{app_id}/appStoreVersions", {"filter[platform]": "IOS", "limit": 50})["data"]
    for v in versions:
        a = v["attributes"]
        if a["versionString"] == version_string and a["appStoreState"] in EDITABLE_STATES:
            return v
    states = ", ".join(f"{v['attributes']['versionString']}={v['attributes']['appStoreState']}" for v in versions)
    sys.exit(f"::error::고칠 수 있는 {version_string} 버전이 없습니다 ({states})")


def editable_app_info(app_id):
    infos = call("GET", f"/v1/apps/{app_id}/appInfos")["data"]
    # 출시된 적 없는 앱은 하나뿐이고, 출시 후에는 '준비 중'인 쪽을 고친다
    for info in infos:
        if info["attributes"].get("appStoreState") != "READY_FOR_SALE":
            return info
    return infos[0]


def upsert_localizations(kind, parent_relationship, parent_type, parent_id, list_path, values_by_locale):
    """언어별 항목을 고치거나 새로 만든다. 이름은 이미 정해진 언어에서는 건드리지 않는다
    (웹에서 정한 이름이 다를 수 있고, 이름은 다른 앱과 겹치면 거부된다)."""
    existing = {loc["attributes"]["locale"]: loc for loc in call("GET", list_path, {"limit": 50})["data"]}
    for locale, values in values_by_locale.items():
        if locale in existing:
            patch(kind, existing[locale]["id"], {k: v for k, v in values.items() if k != "name"})
            print(f"  {kind} {locale}: 수정")
        else:
            create(kind, {"locale": locale, **values},
                   {parent_relationship: {"data": {"type": parent_type, "id": parent_id}}})
            print(f"  {kind} {locale}: 새로 만듦")


def main():
    meta = json.load(open("store/metadata.json"))
    support_url = os.environ["SUPPORT_URL"]
    privacy_url = os.environ["PRIVACY_URL"]
    video_url = os.environ.get("VIDEO_URL", "").strip()

    apps = call("GET", "/v1/apps", {"filter[bundleId]": meta["bundle_id"]})["data"]
    if not apps:
        sys.exit(f"::error::{meta['bundle_id']} 앱이 없습니다")
    app = apps[0]
    app_id = app["id"]
    version = editable_version(app_id, meta["version"])
    version_id = version["id"]
    summary(f"## {app['attributes']['name']} {meta['version']} ({version['attributes']['appStoreState']})")
    if DRY_RUN:
        summary("(dry run: 읽기만 하고 바꾸지 않음)")

    # 1) 앱 정보: 이름·부제·개인정보 처리방침 URL
    info = editable_app_info(app_id)
    upsert_localizations(
        "appInfoLocalizations", "appInfo", "appInfos", info["id"], f"/v1/appInfos/{info['id']}/appInfoLocalizations",
        {loc: {**values, "privacyPolicyUrl": privacy_url} for loc, values in meta["app_info"].items()},
    )

    # 2) 버전 정보: 설명·키워드·프로모션 텍스트·URL
    upsert_localizations(
        "appStoreVersionLocalizations", "appStoreVersion", "appStoreVersions", version_id,
        f"/v1/appStoreVersions/{version_id}/appStoreVersionLocalizations",
        {loc: {**values, "supportUrl": support_url, "marketingUrl": support_url}
         for loc, values in meta["version_localizations"].items()},
    )

    # 3) 심사 메모
    video = (f"is available here: {video_url}" if video_url
             else "is attached to this submission (App Review Information > Attachment).")
    notes = meta["review_notes"].replace("{VIDEO}", video)
    if len(notes) > 4000:
        sys.exit(f"::error::심사 메모가 4000자를 넘습니다 ({len(notes)})")
    detail = call("GET", f"/v1/appStoreVersions/{version_id}/appStoreReviewDetail").get("data")
    if detail:
        patch("appStoreReviewDetails", detail["id"], {"notes": notes, "demoAccountRequired": False})
        contact = detail["attributes"]
        has_contact = all(contact.get(k) for k in ("contactFirstName", "contactLastName", "contactPhone", "contactEmail"))
        print("  심사 메모: 수정")
    else:
        create("appStoreReviewDetails", {"notes": notes, "demoAccountRequired": False},
               {"appStoreVersion": {"data": {"type": "appStoreVersions", "id": version_id}}})
        has_contact = False
        print("  심사 메모: 새로 만듦")

    # 4) 빌드: 처리가 끝난 가장 최근 빌드
    builds = call("GET", "/v1/builds", {
        "filter[app]": app_id, "filter[processingState]": "VALID",
        "filter[preReleaseVersion.version]": meta["version"], "sort": "-uploadedDate", "limit": 1,
    })["data"]
    if builds:
        build = builds[0]
        call("PATCH", f"/v1/appStoreVersions/{version_id}/relationships/build",
             body={"data": {"type": "builds", "id": build["id"]}})
        build_number = build["attributes"]["version"]
    else:
        build_number = None

    # 5) 웹에서 할 일 점검
    summary("\n| 항목 | 상태 |\n|---|---|")
    summary(f"| 이름·부제·설명·키워드·프로모션 (한국어, 영어) | 입력함 |")
    summary(f"| 지원·마케팅 URL | {support_url} |")
    summary(f"| 개인정보 처리방침 URL | {privacy_url} |")
    summary(f"| 심사 메모 | 입력함 ({len(notes)}자){' · 영상 링크 포함' if video_url else ' · 영상은 심사 정보 첨부 파일로'} |")
    summary(f"| 심사 연락처 | {'있음' if has_contact else '**없음: 웹에서 이름·전화·이메일 입력**'} |")
    summary(f"| 빌드 | {build_number or '**처리된 빌드 없음**'} |")

    locs = call("GET", f"/v1/appStoreVersions/{version_id}/appStoreVersionLocalizations", {"limit": 50})["data"]
    for loc in locs:
        sets = call("GET", f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets",
                    {"include": "appScreenshots", "limit": 50}, soft=True) or {}
        counts = {}
        for s in sets.get("data", []):
            n = len(s.get("relationships", {}).get("appScreenshots", {}).get("data", []))
            counts[s["attributes"]["screenshotDisplayType"]] = n
        has_phone = any(k.startswith("APP_IPHONE_6") and n > 0 for k, n in counts.items())
        state = ", ".join(f"{k} {n}장" for k, n in counts.items()) or "없음"
        summary(f"| 스크린샷 {loc['attributes']['locale']} | {state}{'' if has_phone else ' — **iPhone 6.9″ 스크린샷 필요**'} |")

    price = call("GET", f"/v1/appPriceSchedules/{app_id}/manualPrices",
                 {"include": "appPricePoint", "limit": 5}, soft=True) or {}
    points = {p["id"]: p for p in price.get("included", []) if p["type"] == "appPricePoints"}
    prices = [points[m["relationships"]["appPricePoint"]["data"]["id"]]["attributes"].get("customerPrice")
              for m in price.get("data", []) if m["relationships"]["appPricePoint"]["data"]["id"] in points]
    summary(f"| 가격 (기준 국가) | {', '.join(prices) or '**설정 안 됨**'} |")

    summary("\n남은 일: 앱 심사 정보 › 첨부 파일에 영상 올리기(링크를 넣지 않았다면) → 웹에서 '심사를 위해 제출'")


if __name__ == "__main__":
    main()
