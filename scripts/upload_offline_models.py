"""Download offline speech models from upstream, verify SHA-256, and upload to Aliyun OSS."""
import argparse
import base64
from dataclasses import dataclass
from email.utils import formatdate
import hashlib
import hmac
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
from typing import Optional
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlsplit
from urllib.request import Request, urlopen
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
CHUNK_SIZE = 32 * 1024 * 1024
QWEN_UPSTREAM = (
    "https://huggingface.co/csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25/"
    "resolve/68818b2313fe77bd06f6a7c5068ff3ef59d02b8a/"
)
QWEN_PREFIX = "ai-link/models/qwen3-asr-0.6b-int8-2026-03-25/"
SENSEVOICE_UPSTREAM = (
    "https://huggingface.co/csukuangfj/"
    "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/"
    "resolve/2365baeacb507f821a0c8120fcee3d484dba7a07/"
)
SENSEVOICE_PREFIX = "ai-link/models/sensevoice-small-int8-2024-07-17/"
SPEAKERS_PREFIX = "ai-link/models/speakers-v1/"


@dataclass(frozen=True)
class ModelAsset:
    key: str
    upstream: str
    sha256: str
    content_type: str


ASSETS = [
    ModelAsset(
        key=QWEN_PREFIX + "conv_frontend.onnx",
        upstream=QWEN_UPSTREAM + "conv_frontend.onnx",
        sha256="d22dc4423e0940e49884e903d2ea2f7e5567c14fc1aed97e4e26d6b8f208ef9e",
        content_type="application/octet-stream",
    ),
    ModelAsset(
        key=QWEN_PREFIX + "encoder.int8.onnx",
        upstream=QWEN_UPSTREAM + "encoder.int8.onnx",
        sha256="60748d3e6744a57c9c91e1b17424a6c2990567e8adceb0783940c03ed98fa9d9",
        content_type="application/octet-stream",
    ),
    ModelAsset(
        key=QWEN_PREFIX + "decoder.int8.onnx",
        upstream=QWEN_UPSTREAM + "decoder.int8.onnx",
        sha256="4f6885be5959ae26af3089d38ee7972c5fafbeeb1cf8d5e76eab6d8b61ca5771",
        content_type="application/octet-stream",
    ),
    ModelAsset(
        key=QWEN_PREFIX + "tokenizer/merges.txt",
        upstream=QWEN_UPSTREAM + "tokenizer/merges.txt",
        sha256="8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5",
        content_type="text/plain; charset=utf-8",
    ),
    ModelAsset(
        key=QWEN_PREFIX + "tokenizer/tokenizer_config.json",
        upstream=QWEN_UPSTREAM + "tokenizer/tokenizer_config.json",
        sha256="4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c",
        content_type="application/json; charset=utf-8",
    ),
    ModelAsset(
        key=QWEN_PREFIX + "tokenizer/vocab.json",
        upstream=QWEN_UPSTREAM + "tokenizer/vocab.json",
        sha256="ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910",
        content_type="application/json; charset=utf-8",
    ),
    ModelAsset(
        key=SPEAKERS_PREFIX + "model.onnx",
        upstream=(
            "https://huggingface.co/csukuangfj/sherpa-onnx-pyannote-segmentation-3-0/"
            "resolve/9403a6902bb58e3d5ae8c7e77c3422de279db2e0/model.onnx"
        ),
        sha256="220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079",
        content_type="application/octet-stream",
    ),
    ModelAsset(
        key=SPEAKERS_PREFIX + "3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx",
        upstream=(
            "https://github.com/k2-fsa/sherpa-onnx/releases/download/"
            "speaker-recongition-models/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx"
        ),
        sha256="e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25",
        content_type="application/octet-stream",
    ),
    ModelAsset(
        key=SENSEVOICE_PREFIX + "model.int8.onnx",
        upstream=SENSEVOICE_UPSTREAM + "model.int8.onnx",
        sha256="c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51",
        content_type="application/octet-stream",
    ),
    ModelAsset(
        key=SENSEVOICE_PREFIX + "tokens.txt",
        upstream=SENSEVOICE_UPSTREAM + "tokens.txt",
        sha256="f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc",
        content_type="text/plain; charset=utf-8",
    ),
]


def load_oss_config(path: Path) -> dict:
    config = json.loads(path.read_text(encoding="utf-8"))
    for key in ("access_key_id", "access_key_secret", "endpoint", "bucket"):
        if not config.get(key):
            raise ValueError(f"OSS config missing required key: {key}")
    parts = urlsplit(config["endpoint"])
    if parts.scheme != "https" or not parts.hostname:
        raise ValueError("OSS endpoint must be HTTPS")
    return config


def public_url(config: dict, key: str) -> str:
    cdn = config.get("cdn_domain", "").strip("/")
    host = cdn or f'{config["bucket"]}.{urlsplit(config["endpoint"]).netloc}'
    return f"https://{host}/{quote(key, safe='/')}"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def md5_b64_bytes(data: bytes) -> str:
    return base64.b64encode(hashlib.md5(data).digest()).decode("ascii")


def md5_b64_file(path: Path) -> str:
    digest = hashlib.md5()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return base64.b64encode(digest.digest()).decode("ascii")


class OssClient:
    def __init__(self, config: dict):
        self.access_key_id = config["access_key_id"]
        self.access_key_secret = config["access_key_secret"]
        self.bucket = config["bucket"]
        self.host = f"{self.bucket}.{urlsplit(config['endpoint']).netloc}"

    def _request(
        self,
        method: str,
        key: str,
        subresource: str = "",
        headers: Optional[dict] = None,
        data: Optional[bytes] = None,
        timeout: int = 120,
    ):
        req_headers = dict(headers or {})
        date = formatdate(usegmt=True)
        req_headers["Date"] = date
        if data is not None and "Content-Type" not in req_headers:
            req_headers["Content-Type"] = "application/octet-stream"
        content_md5 = req_headers.get("Content-MD5", "")
        content_type = req_headers.get("Content-Type", "")
        oss_headers = sorted(
            (k.lower(), v.strip())
            for k, v in req_headers.items()
            if k.lower().startswith("x-oss-")
        )
        canon_headers = "".join(f"{k}:{v}\n" for k, v in oss_headers)
        canon_resource = f"/{self.bucket}/{key}{subresource}"
        string_to_sign = (
            f"{method}\n{content_md5}\n{content_type}\n{date}\n"
            f"{canon_headers}{canon_resource}"
        )
        signature = base64.b64encode(
            hmac.new(
                self.access_key_secret.encode("utf-8"),
                string_to_sign.encode("utf-8"),
                hashlib.sha1,
            ).digest()
        ).decode("ascii")
        req_headers["Authorization"] = f"OSS {self.access_key_id}:{signature}"
        url = f"https://{self.host}/{quote(key, safe='/')}{subresource}"
        req = Request(url, data=data, headers=req_headers, method=method)
        return urlopen(req, timeout=timeout)

    def head(self, key: str) -> Optional[dict]:
        try:
            with self._request("HEAD", key, timeout=20) as resp:
                return {k.lower(): v for k, v in resp.headers.items()}
        except HTTPError as exc:
            if exc.code == 404:
                return None
            raise RuntimeError(f"OSS HEAD failed for {key}: HTTP {exc.code}") from None

    def put_small(self, key: str, path: Path, headers: dict):
        data = path.read_bytes()
        req_headers = dict(headers)
        req_headers["Content-MD5"] = md5_b64_bytes(data)
        req_headers["Content-Length"] = str(len(data))
        with self._request("PUT", key, headers=req_headers, data=data, timeout=180):
            pass

    def set_public_read(self, key: str):
        with self._request(
            "PUT",
            key,
            subresource="?acl",
            headers={
                "Content-Type": "application/xml",
                "x-oss-object-acl": "public-read",
                "Content-Length": "0",
            },
            data=b"",
            timeout=20,
        ):
            pass

    def put_multipart(self, key: str, path: Path, headers: dict):
        init_headers = {
            k: v
            for k, v in headers.items()
            if k.lower() in {"content-type", "cache-control"}
            or k.lower().startswith("x-oss-meta-")
        }
        with self._request("POST", key, subresource="?uploads", headers=init_headers, data=b"", timeout=30) as resp:
            root = ET.fromstring(resp.read())
        upload_id = root.findtext("UploadId")
        if not upload_id:
            raise RuntimeError(f"OSS InitiateMultipartUpload missing UploadId for {key}")
        parts = []
        size = path.stat().st_size
        total_parts = (size + CHUNK_SIZE - 1) // CHUNK_SIZE
        try:
            with path.open("rb") as fh:
                for part_number in range(1, total_parts + 1):
                    chunk = fh.read(CHUNK_SIZE)
                    chunk_md5 = md5_b64_bytes(chunk)
                    part_headers = {
                        "Content-MD5": chunk_md5,
                        "Content-Type": "application/octet-stream",
                        "Content-Length": str(len(chunk)),
                    }
                    etag = None
                    for attempt in range(3):
                        try:
                            with self._request(
                                "PUT",
                                key,
                                subresource=f"?partNumber={part_number}&uploadId={upload_id}",
                                headers=part_headers,
                                data=chunk,
                                timeout=300,
                            ) as resp:
                                etag = resp.headers.get("ETag")
                                break
                        except (URLError, TimeoutError, HTTPError) as exc:
                            if attempt == 2:
                                raise RuntimeError(
                                    f"Part {part_number}/{total_parts} failed for {key}: {type(exc).__name__}"
                                ) from None
                    if not etag:
                        raise RuntimeError(f"Missing ETag for {key} part {part_number}")
                    parts.append((part_number, etag))
                    print(f"    uploaded part {part_number}/{total_parts} ({len(chunk) / (1024 * 1024):.1f} MB)", flush=True)

            xml_parts = "".join(
                f"<Part><PartNumber>{num}</PartNumber><ETag>{etag}</ETag></Part>"
                for num, etag in parts
            )
            body = f"<CompleteMultipartUpload>{xml_parts}</CompleteMultipartUpload>".encode("utf-8")
            complete_headers = {
                "Content-MD5": md5_b64_bytes(body),
                "Content-Type": "application/xml",
                "Content-Length": str(len(body)),
            }
            with self._request(
                "POST",
                key,
                subresource=f"?uploadId={upload_id}",
                headers=complete_headers,
                data=body,
                timeout=60,
            ):
                pass
            self.set_public_read(key)
        except Exception:
            try:
                with self._request("DELETE", key, subresource=f"?uploadId={upload_id}", timeout=20):
                    pass
            except Exception:
                pass
            raise


def download_upstream(url: str, dest: Path, expected_sha256: str):
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists() and sha256_file(dest) == expected_sha256:
        return
    partial = dest.with_suffix(dest.suffix + ".part")
    cmd = [
        "curl",
        "-fL",
        "--silent",
        "--show-error",
        "--retry",
        "3",
        "--retry-delay",
        "2",
        "-C",
        "-",
        "-o",
        str(partial),
        url,
    ]
    subprocess.run(cmd, check=True)
    actual = sha256_file(partial)
    if actual != expected_sha256:
        partial.unlink(missing_ok=True)
        raise ValueError(f"SHA-256 mismatch for {url}: got {actual}, expected {expected_sha256}")
    partial.replace(dest)


def verify_public_url(url: str, expected_size: int, asset_sha256: str, verify_body: bool = False):
    req = Request(
        url,
        headers={"User-Agent": "AI-Link-Uploader/1.0", "Accept-Encoding": "identity"},
        method="HEAD",
    )
    need_body = verify_body
    with urlopen(req, timeout=20) as resp:
        if resp.status != 200:
            raise RuntimeError(f"Public HEAD {url} returned HTTP {resp.status}")
        raw_length = resp.headers.get("Content-Length")
        if raw_length is not None:
            if int(raw_length) != expected_size:
                raise RuntimeError(f"Public size mismatch for {url}: {raw_length} != {expected_size}")
        else:
            need_body = True
    if need_body:
        digest = hashlib.sha256()
        with urlopen(
            Request(url, headers={"User-Agent": "AI-Link-Uploader/1.0", "Accept-Encoding": "identity"}),
            timeout=60,
        ) as resp:
            while True:
                chunk = resp.read(1024 * 1024)
                if not chunk:
                    break
                digest.update(chunk)
        actual = digest.hexdigest()
        if actual != asset_sha256:
            raise RuntimeError(f"Public SHA-256 mismatch for {url}: {actual} != {asset_sha256}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=ROOT / "localConfig/oss_config.json")
    parser.add_argument("--cache-dir", type=Path, default=None)
    parser.add_argument("--keep-cache", action="store_true")
    parser.add_argument("--only-prefix", default="")
    args = parser.parse_args()

    selected = [a for a in ASSETS if a.key.startswith(args.only_prefix)]
    if not selected:
        raise ValueError(f"No offline model assets match prefix: {args.only_prefix}")

    config = load_oss_config(args.config)
    client = OssClient(config)
    temp_dir = None
    if args.cache_dir is None:
        temp_dir = Path(tempfile.mkdtemp(prefix="offline-models-"))
        cache_dir = temp_dir
    else:
        cache_dir = args.cache_dir
        cache_dir.mkdir(parents=True, exist_ok=True)

    try:
        verified_spots = {}
        for index, asset in enumerate(selected, start=1):
            local_path = cache_dir / asset.key
            print(f"[{index}/{len(selected)}] Fetching {asset.key}", flush=True)
            download_upstream(asset.upstream, local_path, asset.sha256)
            size = local_path.stat().st_size
            existing = client.head(asset.key)
            already_synced = (
                existing is not None
                and existing.get("content-length") == str(size)
                and existing.get("x-oss-meta-sha256") == asset.sha256
            )
            if already_synced:
                print(f"  already present on OSS ({size} bytes), verifying public URL", flush=True)
                client.set_public_read(asset.key)
            else:
                headers = {
                    "x-oss-object-acl": "public-read",
                    "Cache-Control": "public, max-age=31536000, immutable",
                    "Content-Type": asset.content_type,
                    "x-oss-meta-sha256": asset.sha256,
                }
                print(f"  uploading {size / (1024 * 1024):.2f} MB to {asset.key}", flush=True)
                if size > CHUNK_SIZE:
                    client.put_multipart(asset.key, local_path, headers)
                else:
                    client.put_small(asset.key, local_path, headers)

            url = public_url(config, asset.key)
            verify_body = asset.key.endswith(("tokenizer_config.json", "tokens.txt", "model.onnx"))
            verify_public_url(url, size, asset.sha256, verify_body=verify_body)
            verified_spots[asset.key] = (url, size)
            print(f"  OK: {url} ({size} bytes)", flush=True)
        print(f"Uploaded and verified {len(verified_spots)} offline model assets.", flush=True)
    finally:
        if temp_dir is not None and not args.keep_cache:
            shutil.rmtree(temp_dir, ignore_errors=True)


if __name__ == "__main__":
    main()
