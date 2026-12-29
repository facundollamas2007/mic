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
    max_segment_bytes: int = Field(default=2_000_000, gt=0)
    min_free_bytes: int = Field(default=5_000_000_000, ge=0)
    pairing_minutes: int = Field(default=5, ge=1, le=60)
