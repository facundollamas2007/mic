"""Failures the service can answer with. Messages reach the phone: formal Spanish, and nothing internal."""


class ServiceError(Exception):
    status = 500
    message = "No se pudo completar la operación."


class Unauthorized(ServiceError):
    status = 401
    message = "El dispositivo no está autorizado."


class NotFound(ServiceError):
    status = 404
    message = "La conversación no existe o fue eliminada."


class NameTaken(ServiceError):
    status = 409
    message = "Ese nombre ya corresponde a otra persona."


class PairingRejected(ServiceError):
    status = 403
    message = "El código de vinculación no es válido o venció."


class TooManyAttempts(ServiceError):
    status = 429
    message = "Se superó la cantidad de intentos permitidos. Vuelva a intentarlo más tarde."


class InvalidSegment(ServiceError):
    status = 422
    message = "La grabación recibida no es válida."


class SegmentTooLarge(ServiceError):
    status = 413
    message = "La grabación supera el tamaño permitido."


class SegmentConflict(ServiceError):
    status = 409
    message = "Ya existe otra grabación con el mismo identificador."


class StorageFull(ServiceError):
    status = 507
    message = "El equipo no tiene espacio disponible suficiente."
