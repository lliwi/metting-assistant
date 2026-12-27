"""Copia y restauración del almacenamiento de objetos (scripts/backup.sh y restore.sh)."""

import io

import boto3
from moto import mock_aws

from app.ops.objects import export_tar, import_tar
from app.storage import ObjectStorage


class Pipe(io.RawIOBase):
    """Como la tubería de restore.sh: solo lectura, sin seek."""

    def __init__(self, data: bytes) -> None:
        self._data = io.BytesIO(data)

    def readable(self) -> bool:
        return True

    def readinto(self, buffer: memoryview) -> int:  # type: ignore[override]
        chunk = self._data.read(len(buffer))
        buffer[: len(chunk)] = chunk
        return len(chunk)


def _storage(bucket: str) -> ObjectStorage:
    client = boto3.client("s3", region_name="us-east-1")
    client.create_bucket(Bucket=bucket)
    return ObjectStorage(client, bucket)


@mock_aws
def test_objects_survive_export_and_import_through_a_pipe() -> None:
    """Regresión: al restaurar desde una tubería, upload_fileobj fallaba con
    "'_Stream' object has no attribute 'seekable'" (tarfile en modo flujo, Python 3.14)."""
    source = _storage("origen")
    source.put("orgs/a/audio.m4a", b"audio" * 100_000, "audio/mp4")
    source.put("orgs/b/acta.pdf", b"pdf", "application/pdf")
    tar = io.BytesIO()
    assert export_tar(source, tar) == (2, 500_003)

    target = _storage("destino")
    assert import_tar(target, io.BufferedReader(Pipe(tar.getvalue()))) == (2, 500_003)
    body = target.client.get_object(Bucket="destino", Key="orgs/a/audio.m4a")["Body"].read()
    assert body == b"audio" * 100_000
