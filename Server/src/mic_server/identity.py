"""The server's own secrets: its TLS certificate and the key that protects stored segment keys."""

import hashlib
import ipaddress
import os
from datetime import UTC, datetime, timedelta
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.x509.oid import NameOID


def write_private(path: Path, data: bytes) -> None:
    """Creates the file readable only by its owner, from the first byte. Never replaces an existing one."""
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "wb") as file:
        file.write(data)


class Identity:
    def __init__(self, folder: Path, host: str) -> None:
        folder.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.certificate_path = folder / "certificate.pem"
        self.private_key_path = folder / "private-key.pem"
        master_path = folder / "master.key"
        if not self.certificate_path.exists():
            self._create_certificate(host)
        if not master_path.exists():
            write_private(master_path, AESGCM.generate_key(256))
        self._master = AESGCM(master_path.read_bytes())

    @property
    def fingerprint(self) -> str:
        """SHA-256 of the certificate. The phone only talks to a server that presents exactly this one."""
        certificate = x509.load_pem_x509_certificate(self.certificate_path.read_bytes())
        return hashlib.sha256(certificate.public_bytes(serialization.Encoding.DER)).hexdigest()

    def protect(self, secret: bytes, context: bytes) -> bytes:
        nonce = os.urandom(12)
        return nonce + self._master.encrypt(nonce, secret, context)

    def reveal(self, protected: bytes, context: bytes) -> bytes:
        return self._master.decrypt(protected[:12], protected[12:], context)

    def _create_certificate(self, host: str) -> None:
        key = ec.generate_private_key(ec.SECP256R1())
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Mic")])
        try:
            subject: x509.GeneralName = x509.IPAddress(ipaddress.ip_address(host))
        except ValueError:
            subject = x509.DNSName(host)
        now = datetime.now(UTC)
        certificate = (
            x509.CertificateBuilder()
            .subject_name(name)
            .issuer_name(name)
            .public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(days=1))
            .not_valid_after(now + timedelta(days=3650))
            .add_extension(x509.SubjectAlternativeName([subject]), critical=False)
            .sign(key, hashes.SHA256())
        )
        self.private_key_path.unlink(missing_ok=True)
        write_private(
            self.private_key_path,
            key.private_bytes(
                serialization.Encoding.PEM,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            ),
        )
        self.certificate_path.write_bytes(certificate.public_bytes(serialization.Encoding.PEM))
