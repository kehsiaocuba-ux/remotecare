"""TLS certificates, fingerprint pinning and HMAC challenge/response."""
from __future__ import annotations

import datetime
import hashlib
import hmac
import os
import secrets
import ssl
from pathlib import Path


def generate_self_signed(cert_path: Path, key_path: Path, common_name: str = "RemoteCare Console") -> None:
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID

    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common_name)])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (
        x509.CertificateBuilder()
        .subject_name(name)
        .issuer_name(name)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(days=1))
        .not_valid_after(now + datetime.timedelta(days=3650 * 2))
        .sign(key, hashes.SHA256())
    )
    key_path.parent.mkdir(parents=True, exist_ok=True)
    key_path.write_bytes(
        key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
    )
    try:
        os.chmod(key_path, 0o600)
    except OSError:
        pass
    cert_path.write_bytes(cert.public_bytes(serialization.Encoding.PEM))


def cert_fingerprint_from_pem(cert_path: Path) -> str:
    der = ssl.PEM_cert_to_DER_cert(cert_path.read_text())
    return fingerprint(der)


def fingerprint(der: bytes) -> str:
    """SHA-256 of the DER certificate as uppercase hex pairs joined by ':'."""
    d = hashlib.sha256(der).hexdigest().upper()
    return ":".join(d[i:i + 2] for i in range(0, len(d), 2))


def normalize_fingerprint(fp: str) -> str:
    h = "".join(c for c in fp.upper() if c in "0123456789ABCDEF")
    return ":".join(h[i:i + 2] for i in range(0, len(h), 2))


def server_ssl_context(cert_path: Path, key_path: Path) -> ssl.SSLContext:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(str(cert_path), str(key_path))
    return ctx


def client_ssl_context() -> ssl.SSLContext:
    # Certificate validation is done by *pinning* the console's fingerprint
    # right after the handshake (see verify_pinned).  This is stronger than a
    # CA check for a self-hosted deployment: only *your* console is accepted.
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def verify_pinned(ssl_object: ssl.SSLObject, expected_fp: str) -> bool:
    der = ssl_object.getpeercert(binary_form=True)
    if not der:
        return False
    return hmac.compare_digest(fingerprint(der), normalize_fingerprint(expected_fp))


def new_secret() -> str:
    return secrets.token_urlsafe(24)


def new_nonce() -> str:
    return secrets.token_hex(32)


def auth_hmac(secret: str, nonce: str, agent_id: str) -> str:
    return hmac.new(secret.encode(), (nonce + agent_id).encode(), hashlib.sha256).hexdigest()


def check_hmac(secret: str, nonce: str, agent_id: str, mac: str) -> bool:
    return hmac.compare_digest(auth_hmac(secret, nonce, agent_id), str(mac))
