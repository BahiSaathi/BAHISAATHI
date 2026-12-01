# One service for Render: the FastAPI backend also serves the prebuilt Flutter web app
# (deploy/web) on the same origin. Build context: the repository root.
FROM python:3.12-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends postgresql-client \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /srv/backend
COPY backend/pyproject.toml ./
COPY backend/src ./src
RUN pip install --no-cache-dir .
COPY backend/alembic.ini ./
COPY backend/alembic ./alembic
COPY backend/supabase ./supabase
COPY backend/scripts ./scripts
COPY deploy/web /srv/web

ENV PYTHONUNBUFFERED=1 \
    BAHI_WEB_DIR=/srv/web
CMD ["python", "scripts/container_start.py"]
