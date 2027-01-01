"""Settings, read from MIC_* environment variables and checked at startup."""

from pathlib import Path

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="MIC_")

    data_dir: Path = Path.home() / "mic-data"
    # Loopback unless configured: exposing the service to the network has to be a decision.
    bind_host: str = "127.0.0.1"
    port: int = Field(default=8720, ge=1024, le=65535)
    # The address the phone will use, written into the pairing QR.
    public_host: str = "127.0.0.1"
    # If something else passes the phone's connections on, the port it opens. Otherwise, `port`.
    public_port: int | None = Field(default=None, ge=1024, le=65535)
    max_segment_bytes: int = Field(default=2_000_000, gt=0)
    min_free_bytes: int = Field(default=5_000_000_000, ge=0)
    # Where each day gets its folder, to open and read.
    days_dir: Path = Path.home() / "Mic"
    models_dir: Path = Path.home() / ".local/share/mic/models"
    # Where the person lives. Used until the phone says where it is.
    home_zone: str = "UTC"
    day_starts_at: int = Field(default=5, ge=0, le=12)
    # When the day before is read. The phone still sends the end of it in the meantime.
    reading_hour: int = Field(default=6, ge=0, le=23)
    # Files the other programs of this computer lock while they use the graphics card.
    card_locks: list[Path] = []
    # The one the language model locks by itself. Transcribing needs it too; reading must leave it free.
    model_lock: Path | None = None
    # With more than this on the card, in MiB, someone is using it even if nothing is locked.
    card_most_in_use: int = Field(default=600, ge=0)
    # The language model of this computer: its systemd unit, and the commands that turn it on and off.
    # Without a unit, conversations are transcribed and nobody reads them.
    model_unit: str = ""
    model_url: str = "http://127.0.0.1:8080"
    # A shell script that exports the model's key as ANTHROPIC_AUTH_TOKEN.
    model_key_file: Path = Path("/dev/null")
    model_start: Path = Path("/bin/false")
    model_stop: Path = Path("/bin/false")
    pairing_minutes: int = Field(default=5, ge=1, le=60)
