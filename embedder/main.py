import os
import time
from typing import List, Optional

from fastapi import FastAPI, Header, HTTPException
from pydantic import BaseModel
from fastembed import TextEmbedding

MODEL_ID = os.getenv("EMBEDDER_MODEL", "BAAI/bge-small-en-v1.5")
AUTH_TOKEN = os.getenv("EMBEDDER_AUTH_TOKEN", "")
MAX_BATCH = int(os.getenv("EMBEDDER_MAX_BATCH", "64"))
CACHE_DIR = os.getenv("EMBEDDER_CACHE_DIR", "/app/.cache")

print(f"[embedder] loading model={MODEL_ID} cache_dir={CACHE_DIR}", flush=True)
model = TextEmbedding(model_name=MODEL_ID, cache_dir=CACHE_DIR)
_ = list(model.embed(["warmup probe"]))
print("[embedder] ready", flush=True)

app = FastAPI()


class EmbedRequest(BaseModel):
    texts: List[str]


@app.get("/health")
def health():
    return {"status": "ok", "model": MODEL_ID}


def _check_auth(authorization: Optional[str]):
    if not AUTH_TOKEN:
        return
    if authorization != f"Bearer {AUTH_TOKEN}":
        raise HTTPException(status_code=401, detail="unauthorized")


@app.post("/embed")
def embed(req: EmbedRequest, authorization: Optional[str] = Header(default=None)):
    _check_auth(authorization)

    if not req.texts:
        raise HTTPException(status_code=400, detail="texts required")
    if len(req.texts) > MAX_BATCH:
        raise HTTPException(status_code=400, detail=f"batch too large (max {MAX_BATCH})")

    cleaned = [t if t else " " for t in req.texts]
    started = time.time()
    embeddings = [vec.tolist() for vec in model.embed(cleaned)]
    elapsed_ms = int((time.time() - started) * 1000)
    dim = len(embeddings[0]) if embeddings else 0
    print(f"[embedder] batch={len(req.texts)} dim={dim} elapsed={elapsed_ms}ms", flush=True)
    return {"embeddings": embeddings, "dim": dim, "model": MODEL_ID}
