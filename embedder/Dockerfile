FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app

RUN apt-get update \
 && apt-get install -y --no-install-recommends libgomp1 \
 && rm -rf /var/lib/apt/lists/*

COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

RUN mkdir -p /app/.cache

COPY main.py ./

# Prefetch model weights into the image so startup is fast and offline-safe.
RUN python -c "from fastembed import TextEmbedding; m = TextEmbedding(model_name='BAAI/bge-small-en-v1.5', cache_dir='/app/.cache'); list(m.embed(['warmup']))"

EXPOSE 8383

CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8383", "--workers", "1"]
