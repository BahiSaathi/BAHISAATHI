FROM python:3.12-slim

# psql applies supabase/00_bootstrap.sql (it has dollar-quoted DO blocks).
RUN apt-get update \
    && apt-get install -y --no-install-recommends postgresql-client \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /srv/backend
COPY pyproject.toml ./
COPY src ./src
RUN pip install --no-cache-dir .
COPY alembic.ini ./
COPY alembic ./alembic
COPY supabase ./supabase
COPY scripts ./scripts

ENV PYTHONUNBUFFERED=1
EXPOSE 8000
CMD ["python", "scripts/container_start.py"]
