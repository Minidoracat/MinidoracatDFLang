# /// script
# requires-python = ">=3.11"
# dependencies = ["fonttools>=4.50"]
# ///
"""把 dist/<folder>/ 這一包（繁、簡兩種語言）上傳到 Steam 工作坊（Steamworks ISteamUGC，ctypes 載入遊戲的 steam_api64.dll）。

預設只檢查並列出會做的事；加 --yes 才真的連 Steam 上傳。上傳是對外發布，執行前要有使用者明確同意。
檢查（--yes 前也會跑）：verify_mod.py、CHANGELOG.md 與更新說明有這一版、封面大小；README.md 的目前版本、git tag 範例
與「共有整句…」那行的數字要和 workshop.json、建置算出的一致；Steam 的 RunningAppID 要是 0（沒在跑遊戲或家庭共享）。

用法（repo 根目錄，Steam 用戶端要開著並登入擁有 Dwarf Fortress 的帳號）：
  uv run scripts/publish_workshop.py                            # 檢查
  uv run scripts/publish_workshop.py --yes                      # 上傳
  uv run scripts/publish_workshop.py --description-only --yes   # 只換各語言的標題與說明（不傳內容、封面，不留更新說明）
  uv run scripts/publish_workshop.py --description-only --screenshots --yes   # 同上，連截圖一起換（兩次發版之間更新相簿用）
  uv run scripts/publish_workshop.py --check-screenshots        # 只查項目上現有幾張截圖（不改任何東西）
  uv run scripts/publish_workshop.py --verify                   # 只讀：查工作坊上的項目公開、沒被封、大小和 dist 一致
  uv run scripts/publish_workshop.py --retire --yes             # 停用的簡中項目換成「已合併」的標題與說明，設成不公開列出

每次上傳的內容（workshop.json 的 workshop）：dist/<folder>/ 整個資料夾、標籤（tags）、封面（preview，512 動態 GIF）、
更新說明（每種語言的 steam_changelog 檔：本版這一則，第一行要有版本號，依 languages 順序串起來、中間隔一條橫線；CHANGELOG.md 也要先記這一版）。
標題（steam_title）與說明（steam_description 檔）依 Steam 語言分開放：languages 的第一個放在預設（english）欄位，沒有對應在地化欄位的
用戶端看這份；每種語言再各自提交一次，放進它的 steam_language（tchinese、schinese）在地化欄位。更新說明與截圖不分語言，大家看同一份。
加 --screenshots：先刪掉項目上現有的截圖（查得到幾張就刪幾張），再把 screenshots 資料夾裡的截圖依檔名排序一張張上傳（放在 temp/，不進 git）；
和 --description-only 一起用時只換說明與截圖，不傳內容，更新說明不會多一筆。
--retire：停用的項目（retired）只換預設欄位的標題與說明，並設成不公開列出（Unlisted：有連結看得到、搜尋與瀏覽列表找不到，
已訂閱的人照舊看得到）；它的內容不再上傳。不設成私人：私人只有作者看得到，還沒改訂閱的玩家看不到改訂閱的說明。
--yes 上傳內容後會自動跑一次 --verify，並要求項目的更新時間不早於開始上傳前 60 秒，沒過就 exit 1。
提交回 EResult 16（逾時）時 Steam 那邊可能其實已套用，不盲目重送（內容重送會讓更新說明多一筆）：內容與各語言標題、說明等 10 秒
用 Web API 查更新時間有沒有過開始提交的時間，有就當成功，沒有才重送一次；截圖重查張數，刪除或那一張已生效就繼續，沒有才重送一次。
"""
import argparse
import ctypes
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import winreg
from datetime import datetime
from pathlib import Path

from build import KINDS, read_rows, text_counts
from dfpaths import DF

ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / "scripts/workshop.json"
STEAM_API = DF / "steam_api64.dll"
INVALID_HANDLE = (0, 0xFFFFFFFFFFFFFFFF)
PREVIEW_TYPE_IMAGE = 0  # k_EItemPreviewType_Image
VISIBILITY_UNLISTED = 3  # k_ERemoteStoragePublishedFileVisibilityUnlisted
DETAILS_API = "https://api.steampowered.com/ISteamRemoteStorage/GetPublishedFileDetails/v1/"
# 大小上限照家族 PZ MOD 的實測（pz-mod-template 的 publish_workshop.py）：封面 1,024,000 bytes；
# 截圖（AddItemPreviewFile）274 KB 成功、314 KB 回 EResult 25，網頁上傳的 2 MB 上限不適用
PREVIEW_LIMIT = 1_024_000
SHOT_LIMIT = 280_000
# 說明的上限（k_cchPublishedDocumentDescriptionMax）算 UTF-8 bytes：2026-12-01 簡中說明 3,741 字、8,158 bytes 回 EResult 8，7,931 bytes 的繁中成功
DESC_LIMIT = 8000
IMAGE_SUFFIXES = (".jpg", ".jpeg", ".png")


class StringArray(ctypes.Structure):
    _fields_ = [("strings", ctypes.POINTER(ctypes.c_char_p)), ("count", ctypes.c_int32)]


class SubmitTimeout(RuntimeError):
    """SubmitItemUpdate 回 EResult 16（k_EResultTimeout）：Steam 那邊可能已經套用，查過再決定要不要重送"""


class Steam:
    """遊戲附的 steam_api64.dll（ISteamUGC v016）；SteamAPI_Init 讀工作目錄的 steam_appid.txt，放在暫存目錄。"""

    def __init__(self, app_id: int):
        self.prev_cwd = os.getcwd()
        self.tmp = tempfile.mkdtemp(prefix="dflang-workshop-")
        Path(self.tmp, "steam_appid.txt").write_text(str(app_id))
        os.chdir(self.tmp)
        d = self.dll = ctypes.CDLL(str(STEAM_API))
        for name in ("SteamAPI_SteamUser_v021", "SteamAPI_SteamUGC_v016", "SteamAPI_SteamUtils_v010"):
            getattr(d, name).restype = ctypes.c_void_p
        d.SteamAPI_Init.restype = ctypes.c_bool
        d.SteamAPI_GetHSteamPipe.restype = ctypes.c_int32
        d.SteamAPI_ManualDispatch_RunFrame.argtypes = [ctypes.c_int32]
        d.SteamAPI_ISteamUser_BLoggedOn.argtypes = [ctypes.c_void_p]
        d.SteamAPI_ISteamUser_BLoggedOn.restype = ctypes.c_bool
        d.SteamAPI_ISteamUGC_StartItemUpdate.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint64]
        d.SteamAPI_ISteamUGC_StartItemUpdate.restype = ctypes.c_uint64
        for name in ("SetItemTitle", "SetItemDescription", "SetItemContent", "SetItemPreview"):
            fn = getattr(d, "SteamAPI_ISteamUGC_" + name)
            fn.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_char_p]
            fn.restype = ctypes.c_bool
        d.SteamAPI_ISteamUGC_SetItemUpdateLanguage.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_char_p]
        d.SteamAPI_ISteamUGC_SetItemUpdateLanguage.restype = ctypes.c_bool
        d.SteamAPI_ISteamUGC_SetItemVisibility.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_int]
        d.SteamAPI_ISteamUGC_SetItemVisibility.restype = ctypes.c_bool
        d.SteamAPI_ISteamUGC_SetItemTags.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.POINTER(StringArray)]
        d.SteamAPI_ISteamUGC_SetItemTags.restype = ctypes.c_bool
        d.SteamAPI_ISteamUGC_AddItemPreviewFile.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_char_p, ctypes.c_int]
        d.SteamAPI_ISteamUGC_AddItemPreviewFile.restype = ctypes.c_bool
        d.SteamAPI_ISteamUGC_SubmitItemUpdate.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_char_p]
        d.SteamAPI_ISteamUGC_SubmitItemUpdate.restype = ctypes.c_uint64
        d.SteamAPI_ISteamUtils_IsAPICallCompleted.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.POINTER(ctypes.c_bool)]
        d.SteamAPI_ISteamUGC_CreateQueryUGCDetailsRequest.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint64), ctypes.c_uint32]
        d.SteamAPI_ISteamUGC_CreateQueryUGCDetailsRequest.restype = ctypes.c_uint64
        d.SteamAPI_ISteamUGC_SetReturnAdditionalPreviews.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_bool]
        d.SteamAPI_ISteamUGC_SetReturnAdditionalPreviews.restype = ctypes.c_bool
        d.SteamAPI_ISteamUGC_SendQueryUGCRequest.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
        d.SteamAPI_ISteamUGC_SendQueryUGCRequest.restype = ctypes.c_uint64
        d.SteamAPI_ISteamUGC_GetQueryUGCNumAdditionalPreviews.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_uint32]
        d.SteamAPI_ISteamUGC_GetQueryUGCNumAdditionalPreviews.restype = ctypes.c_uint32
        d.SteamAPI_ISteamUGC_ReleaseQueryUGCRequest.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
        d.SteamAPI_ISteamUGC_ReleaseQueryUGCRequest.restype = ctypes.c_bool
        d.SteamAPI_ISteamUGC_RemoveItemPreview.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_uint32]
        d.SteamAPI_ISteamUGC_RemoveItemPreview.restype = ctypes.c_bool
        d.SteamAPI_ISteamUtils_IsAPICallCompleted.restype = ctypes.c_bool
        d.SteamAPI_ISteamUtils_GetAPICallResult.argtypes = [
            ctypes.c_void_p, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_bool)]
        d.SteamAPI_ISteamUtils_GetAPICallResult.restype = ctypes.c_bool
        d.SteamAPI_ManualDispatch_Init()
        if not d.SteamAPI_Init():
            self.close(shutdown=False)
            raise RuntimeError("SteamAPI_Init 失敗：Steam 用戶端沒開、沒登入，或帳號沒有 Dwarf Fortress")
        self.user, self.ugc, self.utils = d.SteamAPI_SteamUser_v021(), d.SteamAPI_SteamUGC_v016(), d.SteamAPI_SteamUtils_v010()
        self.pipe = d.SteamAPI_GetHSteamPipe()
        if not d.SteamAPI_ISteamUser_BLoggedOn(self.user):
            raise RuntimeError("Steam 沒有登入")

    def close(self, shutdown: bool = True) -> None:
        if shutdown:
            self.dll.SteamAPI_Shutdown()
        os.chdir(self.prev_cwd)

    def wait(self, call: int, callback_id: int, size: int) -> bytes:
        failed = ctypes.c_bool(False)
        deadline = time.time() + 3600
        while time.time() < deadline:
            self.dll.SteamAPI_ManualDispatch_RunFrame(self.pipe)
            if self.dll.SteamAPI_ISteamUtils_IsAPICallCompleted(self.utils, call, ctypes.byref(failed)):
                buf = ctypes.create_string_buffer(size)
                ok = self.dll.SteamAPI_ISteamUtils_GetAPICallResult(self.utils, call, buf, size, callback_id, ctypes.byref(failed))
                if not ok or failed.value:
                    raise RuntimeError(f"Steam 呼叫 {callback_id} 失敗")
                return buf.raw
            time.sleep(0.5)
        raise RuntimeError("等待 Steam 回應超時")

    def start(self, app_id: int, file_id: int) -> int:
        handle = self.dll.SteamAPI_ISteamUGC_StartItemUpdate(self.ugc, app_id, file_id)
        if handle in INVALID_HANDLE:
            raise RuntimeError("StartItemUpdate 失敗")
        return handle

    def submit(self, handle: int, note: str) -> None:
        # SubmitItemUpdateResult_t（k_iSteamUGCCallbacks + 4）：EResult@0、需要接受協議@4、PublishedFileId@8
        raw = self.wait(self.dll.SteamAPI_ISteamUGC_SubmitItemUpdate(self.ugc, handle, note.encode("utf-8")), 3404, 16)
        result = int.from_bytes(raw[:4], "little")
        if result == 16:
            raise SubmitTimeout("SubmitItemUpdate EResult=16（逾時）")
        if result != 1:
            raise RuntimeError(f"SubmitItemUpdate EResult={result}")
        if raw[4]:
            raise RuntimeError("需要先到 Steam 網頁接受工作坊法律協議")

    def update(self, app_id: int, file_id: int, workshop: dict, default: dict, content: Path, note: str) -> None:
        """內容、標籤、封面與預設（english）欄位的標題、說明，連同更新說明一次提交"""
        d, ugc = self.dll, self.ugc
        handle = self.start(app_id, file_id)
        tags = [t.encode() for t in workshop["tags"]]
        array = StringArray((ctypes.c_char_p * len(tags))(*tags), len(tags))
        steps = [
            d.SteamAPI_ISteamUGC_SetItemTitle(ugc, handle, default["steam_title"].encode("utf-8")),
            d.SteamAPI_ISteamUGC_SetItemDescription(ugc, handle, read(default["steam_description"]).encode("utf-8")),
            d.SteamAPI_ISteamUGC_SetItemContent(ugc, handle, str(content).encode("utf-8")),
            d.SteamAPI_ISteamUGC_SetItemTags(ugc, handle, ctypes.byref(array)),
            d.SteamAPI_ISteamUGC_SetItemPreview(ugc, handle, str(ROOT / workshop["preview"]).encode("utf-8")),
        ]
        if not all(steps):
            raise RuntimeError(f"Steam 拒絕了部分欄位：{steps}")
        self.submit(handle, note)

    def set_text(self, app_id: int, file_id: int, title: str, description: str, steam_language: str | None = None,
                 visibility: int | None = None) -> None:
        """只換標題與說明（visibility 有給時一起換可見性），更新說明留空；steam_language（tchinese、schinese…）是那個語言的
        在地化欄位，None 是預設（english）欄位"""
        d, ugc = self.dll, self.ugc
        handle = self.start(app_id, file_id)
        steps = [] if steam_language is None else [d.SteamAPI_ISteamUGC_SetItemUpdateLanguage(ugc, handle, steam_language.encode())]
        steps += [d.SteamAPI_ISteamUGC_SetItemTitle(ugc, handle, title.encode("utf-8")),
                  d.SteamAPI_ISteamUGC_SetItemDescription(ugc, handle, description.encode("utf-8"))]
        if visibility is not None:
            steps.append(d.SteamAPI_ISteamUGC_SetItemVisibility(ugc, handle, visibility))
        if not all(steps):
            raise RuntimeError(f"Steam 拒絕了標題或說明（{steam_language or 'english'}）：{steps}")
        self.submit(handle, "")

    def add_screenshot(self, app_id: int, file_id: int, path: Path) -> None:
        # 一次提交只能帶一張（家族 PZ MOD 實測多張同批回 EResult 25），每張各自提交，更新說明留空
        handle = self.start(app_id, file_id)
        if not self.dll.SteamAPI_ISteamUGC_AddItemPreviewFile(self.ugc, handle, str(path).encode("utf-8"), PREVIEW_TYPE_IMAGE):
            raise RuntimeError(f"AddItemPreviewFile 拒絕：{path.name}")
        self.submit(handle, "")

    def count_screenshots(self, file_id: int) -> int:
        """項目上現有幾張額外預覽圖（截圖）。SteamUGCQueryCompleted_t（k_iSteamUGCCallbacks + 1）：handle@0、EResult@8、
        回傳筆數@12、總筆數@16、是否快取@20、下一頁游標 char[256]@21，對齊 8 共 280 bytes"""
        d, ugc = self.dll, self.ugc
        ids = (ctypes.c_uint64 * 1)(file_id)
        query = d.SteamAPI_ISteamUGC_CreateQueryUGCDetailsRequest(ugc, ids, 1)
        if query in INVALID_HANDLE:
            raise RuntimeError("CreateQueryUGCDetailsRequest 失敗")
        try:
            d.SteamAPI_ISteamUGC_SetReturnAdditionalPreviews(ugc, query, True)
            raw = self.wait(d.SteamAPI_ISteamUGC_SendQueryUGCRequest(ugc, query), 3401, 280)
            if int.from_bytes(raw[8:12], "little") != 1 or int.from_bytes(raw[12:16], "little") != 1:
                raise RuntimeError(f"查詢項目失敗：EResult={int.from_bytes(raw[8:12], 'little')}")
            return d.SteamAPI_ISteamUGC_GetQueryUGCNumAdditionalPreviews(ugc, query, 0)
        finally:
            d.SteamAPI_ISteamUGC_ReleaseQueryUGCRequest(ugc, query)

    def remove_screenshots(self, app_id: int, file_id: int, count: int) -> None:
        # 從最後一張往前刪，前面的編號不會因為刪掉後面的而移動
        handle = self.start(app_id, file_id)
        if not all(self.dll.SteamAPI_ISteamUGC_RemoveItemPreview(self.ugc, handle, i) for i in reversed(range(count))):
            raise RuntimeError("RemoveItemPreview 拒絕")
        self.submit(handle, "")


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


def screenshots(workshop: dict) -> list[Path]:
    folder = ROOT / workshop["screenshots"]
    return sorted(p for p in folder.iterdir() if p.suffix.lower() in IMAGE_SUFFIXES) if folder.is_dir() else []


def submit_checked(file_id: int, what: str, action) -> None:
    """action 提交一次；逾時就等 10 秒查 Web API 的 time_updated，不早於開始提交前 60 秒（和 verify 同一個容許值：本機與 Steam
    的時鐘差、秒數截斷都不會誤判成沒套用而重送內容，讓更新說明多一筆）就當已套用，否則重送一次"""
    started = int(time.time()) - 60
    try:
        return action()
    except SubmitTimeout:
        print(f"{what}：提交回 EResult 16（逾時），等 10 秒查工作坊有沒有套用")
    time.sleep(10)
    try:
        updated = int(item_details(file_id)["time_updated"])
    except (OSError, ValueError, KeyError, IndexError) as e:
        raise RuntimeError(f"{what}：逾時後查不到工作坊是否已套用（{e}），先跑 --verify 再決定要不要重傳") from e
    if updated >= started:
        print(f"{what}：工作坊更新時間 {datetime.fromtimestamp(updated):%H:%M:%S} 不早於開始提交前 60 秒，當成已套用，不重送")
        return
    print(f"{what}：工作坊沒有套用，重送一次")
    action()


def localize(steam: Steam, app_id: int, file_id: int, languages: list[dict]) -> None:
    """每種語言的標題與說明各自提交一次，放進它的 steam_language 在地化欄位"""
    for language in languages:
        submit_checked(file_id, f"{language['lang']} 標題、說明", lambda: steam.set_text(
            app_id, file_id, language["steam_title"], read(language["steam_description"]), language["steam_language"]))
        print(f"{language['lang']}（{language['steam_language']}）：標題、說明已更新")


def shot_problems(workshop: dict) -> list[str]:
    shots = screenshots(workshop)
    if not shots:
        return [f"{workshop['screenshots']} 沒有截圖"]
    return [f"截圖 {p.name} {p.stat().st_size:,} bytes，超過 {SHOT_LIMIT:,}" for p in shots if p.stat().st_size > SHOT_LIMIT]


def replace_screenshots(steam: Steam, app_id: int, file_id: int, workshop: dict) -> None:
    """先刪掉項目上現有的截圖，再照檔名順序一張張上傳 screenshots 資料夾的"""
    old = steam.count_screenshots(file_id)
    if old:
        try:
            steam.remove_screenshots(app_id, file_id, old)
        except SubmitTimeout:
            left = steam.count_screenshots(file_id)
            print(f"刪舊截圖回 EResult 16（逾時），重查剩 {left} 張" + ("，再刪一次" if left else "，其實已刪掉"))
            if left:
                steam.remove_screenshots(app_id, file_id, left)
    print(f"刪掉舊截圖 {old} 張")
    shots = screenshots(workshop)
    for k, shot in enumerate(shots, 1):
        try:
            steam.add_screenshot(app_id, file_id, shot)  # 中途失敗時前面幾張已生效，剩下的到工作坊頁面補
        except SubmitTimeout:
            landed = steam.count_screenshots(file_id) >= k
            print(f"截圖 {shot.name} 回 EResult 16（逾時），" + ("重查已生效" if landed else "重查沒生效，重送一次"))
            if not landed:
                steam.add_screenshot(app_id, file_id, shot)
        print(f"截圖 {k}/{len(shots)} {shot.name}")


def preflight(config: dict, with_shots: bool) -> list[str]:
    problems = []
    if subprocess.run(["uv", "run", "scripts/verify_mod.py"], cwd=ROOT, capture_output=True).returncode != 0:
        problems.append("verify_mod.py 沒有全過")
    version = config["version"]["displayed"]
    # 發版前先在 CHANGELOG.md 記這一版，工作坊的更新說明再由它整理成玩家看得懂的重點
    changelog = ROOT / "CHANGELOG.md"
    if f"## [{version}]" not in (changelog.read_text(encoding="utf-8") if changelog.is_file() else ""):
        problems.append(f"CHANGELOG.md 沒有 {version} 這一版")
    if not (ROOT / "dist" / config["folder"] / "info.txt").is_file():
        problems.append(f"dist/{config['folder']} 沒建置，先跑 scripts/build.py")
    for language in config["languages"]:
        lang = language["lang"]
        if not (ROOT / language["steam_description"]).is_file():
            problems.append(f"{lang}：缺說明檔 {language['steam_description']}")
        notes = ROOT / language["steam_changelog"]
        if version not in (notes.read_text(encoding="utf-8").split("\n", 1)[0] if notes.is_file() else ""):
            problems.append(f"{lang}：更新說明 {language['steam_changelog']} 的第一行沒有 {version}，先寫這一版的")
    workshop = config["workshop"]
    cover = ROOT / workshop["preview"]
    if not cover.is_file():
        problems.append(f"缺封面 {workshop['preview']}")
    elif cover.stat().st_size > PREVIEW_LIMIT:
        problems.append(f"封面 {cover.stat().st_size:,} bytes，超過 {PREVIEW_LIMIT:,}")
    problems += readme_problems(config)
    problems += steam_running_problems()
    if with_shots:
        problems += shot_problems(workshop)
    return problems


def readme_problems(config: dict) -> list[str]:
    """README.md 的目前版本、git tag 範例照 workshop.json；「共有整句…」那行照建置算第一種語言的數字（同 build.py 印的）"""
    version = config["version"]["displayed"]
    readme = read("README.md")
    problems = []
    if f"- 目前版本 {version}（" not in readme:
        problems.append(f"README.md「- 目前版本」那行不是 {version}")
    tag = f'git tag -a v{version} -m "{version}" && git push origin v{version}'
    if tag not in readme:
        problems.append(f"README.md 的 git tag 範例要改成：{tag}")
    texts = {kind: read_rows(kind) for kind in KINDS}
    a, b, c, d = text_counts(texts, read_rows("names"), config["languages"][0]["lang"])
    line = f"共有整句 {a:,} 條、句型 {b:,} 條、依畫面譯文 {c:,} 條、名稱字表 {d:,} 條、音譯表 {len(read_rows('translit')):,} 個音節。"
    if line not in readme.splitlines():
        old = next((s for s in readme.splitlines() if s.startswith("共有整句")), "（找不到這一行）")
        problems.append(f"README.md「{old}」要照建置的數字改成「{line}」")
    return problems


def steam_running_problems() -> list[str]:
    """Steam 正在跑遊戲（含家庭共享借出去的）時上傳會卡住或失敗，登錄檔的 RunningAppID 要是 0"""
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam") as key:
            app = winreg.QueryValueEx(key, "RunningAppID")[0]
    except OSError as e:
        return [f"讀不到登錄檔 HKCU\\Software\\Valve\\Steam 的 RunningAppID（{e}），Steam 有裝、有開過嗎"]
    if not app:
        return []
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, rf"Software\Valve\Steam\Apps\{app}") as key:
            name = f"（{winreg.QueryValueEx(key, 'Name')[0]}）"
    except OSError:
        name = ""
    return [f"Steam 正在執行遊戲或家庭共享，RunningAppID={app}{name}，關掉再上傳；"
            "那個遊戲若已經關了（工作管理員找不到）就是 Steam 旗標沒清掉，重開 Steam"]


def screenshot_count(app_id: int, file_id: int, steam: Steam | None) -> str:
    """同 --check-screenshots；沒給 steam 就自己開一個，Steam 用戶端連不上時回傳原因，不中斷"""
    own = steam is None
    try:
        steam = steam or Steam(app_id)
        return f"{steam.count_screenshots(file_id)} 張"
    except (OSError, RuntimeError) as e:
        return f"查不到（{e}）"
    finally:
        if own and steam:
            steam.close()


def item_details(file_id: int) -> dict:
    """公開的 Steam Web API GetPublishedFileDetails；連不上或格式不對時丟 OSError、ValueError、KeyError、IndexError"""
    body = urllib.parse.urlencode({"itemcount": 1, "publishedfileids[0]": file_id}).encode()
    with urllib.request.urlopen(DETAILS_API, body, timeout=30) as resp:
        return json.load(resp)["response"]["publishedfiledetails"][0]


def verify(config: dict, steam: Steam | None = None, since: float | None = None) -> bool:
    """只讀：用公開的 Steam Web API 查工作坊上的項目公開、沒被封、file_size 等於 dist/<folder>/ 所有檔案大小總和；
    since 有給時更新時間（time_updated）不能早於它。印出標題、更新時間、訂閱數與截圖張數"""
    file_id = int(config["workshop"]["published_file_id"])
    try:
        item = item_details(file_id)
    except (OSError, ValueError, KeyError, IndexError) as e:
        print(f"FAIL 查不到工作坊項目 {file_id}：{e}")
        return False
    if item.get("result") != 1:
        print(f"FAIL 工作坊項目 {file_id} result={item.get('result')}（1 才是找到）")
        return False
    local = sum(p.stat().st_size for p in (ROOT / "dist" / config["folder"]).rglob("*") if p.is_file())
    updated = int(item["time_updated"])
    print(f"{file_id}「{item['title']}」  更新於 {datetime.fromtimestamp(updated):%Y-%m-%d %H:%M:%S}  "
          f"訂閱 {item['subscriptions']:,}  工作坊 {int(item['file_size']):,} bytes / dist {local:,} bytes  "
          f"截圖 {screenshot_count(config['app_id'], file_id, steam)}")
    problems = []
    if int(item["visibility"]) != 0:
        problems.append(f"項目不是公開的：visibility={item['visibility']}")
    if int(item["banned"]):
        problems.append(f"項目被封鎖：{item.get('ban_reason', '')}")
    if int(item["file_size"]) != local:
        problems.append(f"工作坊的 file_size {int(item['file_size']):,} 和 dist/{config['folder']} 的 {local:,} bytes 不同")
    if since is not None and updated < since:
        problems.append(f"更新時間 {datetime.fromtimestamp(updated):%H:%M:%S} 早於開始上傳前 60 秒，這次上傳可能沒生效")
    print("\n".join("FAIL " + p for p in problems) if problems else "工作坊項目檢查通過")
    return not problems


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--screenshots", action="store_true", help="也換掉截圖：刪掉項目上現有的，再傳 screenshots 資料夾的（可以和 --description-only 一起用）")
    ap.add_argument("--check-screenshots", action="store_true", help="只查項目上現有幾張截圖，不改任何東西")
    ap.add_argument("--verify", action="store_true", help="只讀：查工作坊上的項目公開、沒被封、大小和 dist 一致，不上傳")
    ap.add_argument("--description-only", action="store_true", help="只換各語言的標題與說明（steam_title、steam_description 檔），不傳內容與封面")
    ap.add_argument("--retire", action="store_true", help="停用的項目（retired）換成「已合併」的標題與說明，設成不公開列出")
    ap.add_argument("--yes", action="store_true", help="真的上傳；沒加只做檢查")
    args = ap.parse_args()
    config = json.loads(CONFIG.read_text(encoding="utf-8"))
    app_id, workshop, languages = config["app_id"], config["workshop"], config["languages"]
    file_id = int(workshop["published_file_id"])
    default = languages[0]  # 預設（english）欄位放第一個語言的標題與說明

    if args.check_screenshots:
        steam = Steam(app_id)
        try:
            print(f"{file_id} 現有截圖 {steam.count_screenshots(file_id)} 張")
        finally:
            steam.close()
        return 0

    if args.verify:
        return 0 if verify(config) else 1

    if args.retire:
        retired = config["retired"]
        print(f"停用項目 {retired['published_file_id']}：標題「{retired['steam_title']}」  說明 ← {retired['steam_description']}")
        if not (ROOT / retired["steam_description"]).is_file():
            print(f"FAIL 缺說明檔 {retired['steam_description']}")
            return 1
        if not args.yes:
            print("加 --yes 才會上傳。")
            return 0
        steam = Steam(app_id)
        try:
            steam.set_text(app_id, int(retired["published_file_id"]), retired["steam_title"], read(retired["steam_description"]),
                           visibility=VISIBILITY_UNLISTED)
        finally:
            steam.close()
        print(f"停用項目已更新（不公開列出） https://steamcommunity.com/sharedfiles/filedetails/?id={retired['published_file_id']}")
        return 0

    for language in languages:
        slots = ("english、" if language is default else "") + language["steam_language"]
        print(f"{language['lang']}（{slots}）：標題「{language['steam_title']}」  說明 ← {language['steam_description']}"
              + ("" if args.description_only else f"  更新說明 ← {language['steam_changelog']}"))
    too_long = [f"{language['steam_description']} {n:,} bytes，超過 Steam 說明上限 {DESC_LIMIT:,}" for language in languages
                if (n := len(read(language["steam_description"]).encode("utf-8"))) > DESC_LIMIT]
    if too_long:
        print("\n".join("FAIL " + p for p in too_long))
        return 1

    if args.description_only:
        if args.screenshots:
            print(f"截圖 {len(screenshots(workshop))} 張（先刪掉現有的）")
            problems = shot_problems(workshop)
            if problems:
                print("\n".join("FAIL " + p for p in problems))
                return 1
        if not args.yes:
            print("加 --yes 才會上傳。")
            return 0
        steam = Steam(app_id)
        try:
            steam.set_text(app_id, file_id, default["steam_title"], read(default["steam_description"]))
            print("預設（english）欄位：標題、說明已更新")
            localize(steam, app_id, file_id, languages)
            if args.screenshots:
                replace_screenshots(steam, app_id, file_id, workshop)
        finally:
            steam.close()
        return 0

    problems = preflight(config, args.screenshots)
    print(f"更新 {file_id} ← dist/{config['folder']}  封面 {workshop['preview']}"
          + (f"  截圖 {len(screenshots(workshop))} 張（先刪掉現有的）" if args.screenshots else ""))
    if problems:
        print("\n".join("FAIL " + p for p in problems))
        return 1
    if not args.yes:
        print("檢查通過；加 --yes 才會上傳。")
        return 0

    started = time.time()
    steam = Steam(app_id)
    try:
        notes = "\n\n[hr][/hr]\n\n".join(read(language["steam_changelog"]).strip() for language in languages)
        submit_checked(file_id, "內容上傳", lambda: steam.update(
            app_id, file_id, workshop, default, ROOT / "dist" / config["folder"], notes))
        print("內容、標籤、封面、更新說明與預設欄位的標題、說明已上傳")
        localize(steam, app_id, file_id, languages)
        if args.screenshots:
            replace_screenshots(steam, app_id, file_id, workshop)
        print(f"上傳完成 https://steamcommunity.com/sharedfiles/filedetails/?id={file_id}")
        return 0 if verify(config, steam, since=started - 60) else 1
    finally:
        steam.close()


if __name__ == "__main__":
    sys.exit(main())
