"""Step 6 dataset for the export deduplication measurement. Standard library only.

  python3 bulk-load.py <base-url> load   <first-id> <count>   insert ids first-id..first-id+count-1
  python3 bulk-load.py <base-url> update <max-id>   <count>   upsert <count> random ids in 1..max-id

Collection "bench": int64 primary key "id", 128-dimension float vector "vector",
created on first use. Every vector is random (random.random()), so no two rows
share content and Kopia cannot deduplicate rows against each other.
"""
import json
import random
import sys
import urllib.request

BASE = sys.argv[1].rstrip("/") + "/v2/vectordb"
MODE, A, N = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
DIM, BATCH = 128, 1000


def post(path, body):
    req = urllib.request.Request(BASE + path, data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=120) as r:
        res = json.loads(r.read())
    if res.get("code") != 0:
        raise SystemExit(f"{path}: {res}")
    return res


if not post("/collections/has", {"collectionName": "bench"})["data"]["has"]:
    post("/collections/create", {"collectionName": "bench", "dimension": DIM})

if MODE == "load":
    ids = list(range(A, A + N))
    path = "/entities/insert"
elif MODE == "update":
    ids = random.sample(range(1, A + 1), N)
    path = "/entities/upsert"
else:
    raise SystemExit("mode must be load or update")

for i in range(0, len(ids), BATCH):
    rows = [{"id": k, "vector": [random.random() for _ in range(DIM)]} for k in ids[i:i + BATCH]]
    post(path, {"collectionName": "bench", "data": rows})
print(f"{MODE}: {len(ids)} rows done")
print("count:", post("/entities/query", {"collectionName": "bench", "filter": "",
                                         "outputFields": ["count(*)"]})["data"])
