ARG PYTHON_IMAGE=docker.io/library/python:3.14.10-slim-trixie

FROM ${PYTHON_IMAGE} AS builder
COPY --from=ghcr.io/astral-sh/uv:0.13.13 /uv /bin/uv
ENV UV_COMPILE_BYTECODE=1 UV_LINK_MODE=copy UV_PYTHON_DOWNLOADS=never
WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --locked --no-dev
COPY alembic.ini ./
COPY migrations ./migrations
COPY app ./app

FROM ${PYTHON_IMAGE} AS runtime
# Pango y fuentes: WeasyPrint las necesita para exportar a PDF.
RUN apt-get update \
    && apt-get install -y --no-install-recommends libpango-1.0-0 libpangoft2-1.0-0 \
       libharfbuzz-subset0 fonts-dejavu-core \
    && rm -rf /var/lib/apt/lists/*
RUN useradd --system --uid 10001 --no-create-home --shell /usr/sbin/nologin app
WORKDIR /app
ENV PATH=/app/.venv/bin:$PATH PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
COPY --from=builder /app /app

FROM runtime AS api
USER 10001
EXPOSE 8000
# --graceful-timeout: las conexiones SSE no terminan solas; al reiniciar se cortan tras 10 s.
# Procesos: WEB_CONCURRENCY (gunicorn la lee). --keep-alive mayor que el de nginx hacia la API
# (60 s): si la API cierra antes una conexión reutilizable, nginx devuelve 502 en algunos POST.
ENV WEB_CONCURRENCY=4
CMD ["gunicorn", "app.main:app", "-k", "uvicorn_worker.UvicornWorker", "-b", "0.0.0.0:8000", "--worker-tmp-dir", "/tmp", "--graceful-timeout", "10", "--keep-alive", "75"]

FROM runtime AS worker
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir /scratch /models && chown 10001 /scratch /models
USER 10001
CMD ["celery", "-A", "app.worker.celery_app", "worker", "--loglevel=INFO", "--concurrency=2", "-Q", "default,media,asr,llm,exports"]

# Variante con GPU NVIDIA para worker-asr (infra/compose/gpu.yaml): añade cuBLAS y cuDNN 9,
# que ctranslate2 carga en tiempo de ejecución, y pyannote (PyTorch) para identificar
# hablantes en local. El driver lo aporta el host vía CDI.
FROM builder AS builder-gpu
RUN uv sync --locked --no-dev --group gpu --group diarization

FROM worker AS worker-gpu
COPY --from=builder-gpu /app/.venv /app/.venv
ENV LD_LIBRARY_PATH=/app/.venv/lib/python3.14/site-packages/nvidia/cublas/lib:/app/.venv/lib/python3.14/site-packages/nvidia/cudnn/lib
