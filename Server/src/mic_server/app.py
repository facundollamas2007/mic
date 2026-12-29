"""HTTP API used by the phone. Every route except health and pairing requires a paired device."""

import base64
import binascii
import time
from collections import deque
from typing import Annotated, Literal
from uuid import UUID

from fastapi import Depends, FastAPI, Header, Request, Response
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field, StringConstraints

from . import segments
from .config import Settings
from .errors import InvalidSegment, SegmentTooLarge, ServiceError, TooManyAttempts, Unauthorized
from .storage import Storage

PAIRING_ATTEMPTS_PER_MINUTE = 10


class PairRequest(BaseModel):
    code: Annotated[str, StringConstraints(min_length=20, max_length=100)]
    device_name: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=80)]


class PairResponse(BaseModel):
    device_id: UUID
    token: str


class MissingRequest(BaseModel):
    ids: Annotated[list[UUID], Field(max_length=500)]


class MissingResponse(BaseModel):
    missing: list[UUID]


class StoredResponse(BaseModel):
    status: Literal["stored", "already_stored"]


class AttemptLimit:
    def __init__(self, per_minute: int) -> None:
        self._limit = per_minute
        self._recent: deque[float] = deque()

    def check(self) -> None:
        now = time.monotonic()
        while self._recent and now - self._recent[0] > 60:
            self._recent.popleft()
        if len(self._recent) >= self._limit:
            raise TooManyAttempts
        self._recent.append(now)


def create_app(settings: Settings, storage: Storage) -> FastAPI:
    app = FastAPI(title="Mic", docs_url=None, redoc_url=None, openapi_url=None)
    pairing_limit = AttemptLimit(PAIRING_ATTEMPTS_PER_MINUTE)

    @app.exception_handler(ServiceError)
    async def service_error(_: Request, error: ServiceError) -> JSONResponse:
        return JSONResponse({"message": error.message}, status_code=error.status)

    def device(authorization: Annotated[str, Header()] = "") -> UUID:
        scheme, _, token = authorization.partition(" ")
        if scheme.lower() != "bearer" or not token:
            raise Unauthorized
        return storage.authenticate(token)

    Device = Annotated[UUID, Depends(device)]

    @app.get("/v1/health")
    def health() -> dict[str, str]:
        return {"status": "ok"}

    @app.post("/v1/pair")
    def pair(body: PairRequest) -> PairResponse:
        pairing_limit.check()
        device_id, token = storage.pair(body.code, body.device_name)
        return PairResponse(device_id=device_id, token=token)

    @app.post("/v1/segments/missing", dependencies=[Depends(device)])
    def missing(body: MissingRequest) -> MissingResponse:
        return MissingResponse(missing=storage.missing(body.ids))

    @app.put("/v1/segments/{segment_id}")
    async def upload(
        segment_id: UUID,
        request: Request,
        response: Response,
        device_id: Device,
        x_segment_key: Annotated[str, Header(max_length=64)],
    ) -> StoredResponse:
        try:
            key = base64.b64decode(x_segment_key, validate=True)
        except binascii.Error as error:
            raise InvalidSegment from error
        if len(key) != 32:
            raise InvalidSegment
        data = bytearray()
        async for chunk in request.stream():
            data += chunk
            if len(data) > settings.max_segment_bytes:
                raise SegmentTooLarge

        def store() -> bool:
            content = bytes(data)
            segment = segments.parse(content, key)
            if segment.id != segment_id:
                raise InvalidSegment
            return storage.add_segment(device_id, segment, content, key)

        created = await run_in_threadpool(store)
        response.status_code = 201 if created else 200
        return StoredResponse(status="stored" if created else "already_stored")

    return app
