#!/usr/bin/env python3
"""Test tool for the Weaviate blueprint. Standard library only (runs in python:3.12-slim).

  wv.py URL seed             create BackupTest (replication factor 3) with 3 known objects
  wv.py URL check-seed       exit 0 if BackupTest holds exactly the 3 seed objects
  wv.py URL write            writer: insert Stress objects seq=1,2,3,... in batches of 50,
                             print "ACK <n>" when Weaviate acknowledged every seq up to n
  wv.py URL check-stress ACK exit 0 if Stress holds seq 1..N with no gap, N >= ACK, and a
                             nearVector search finds a sample of them by their vector
  wv.py URL load FIRST COUNT [DIM]   upsert Bench objects FIRST..FIRST+COUNT-1, random vectors
  wv.py URL update COUNT MAXID [DIM] upsert COUNT Bench objects at random ids <= MAXID
  wv.py URL counts           print the object count of every collection

Object ids are derived from the sequence number (uuid5), so a batch sent twice
overwrites instead of creating a duplicate, and a count equal to the maximum seq
proves that 1..max are all present.
"""
import json, random, sys, time, urllib.request, urllib.error, uuid

NS = uuid.UUID("6f1c3c1e-0000-4000-8000-000000000000")
URL = sys.argv[1].rstrip("/")


def req(method, path, body=None, timeout=60):
    data = json.dumps(body).encode() if body is not None else None
    r = urllib.request.Request(URL + path, data=data, method=method,
                               headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(r, timeout=timeout) as resp:
        raw = resp.read()
        return json.loads(raw) if raw else None


def gql(q):
    res = req("POST", "/v1/graphql", {"query": q})
    if res.get("errors"):
        raise RuntimeError(res["errors"])
    return res["data"]


def oid(cls, n):
    return str(uuid.uuid5(NS, f"{cls}-{n}"))


def ensure(cls, props, shards=3, factor=1):
    names = [c["class"] for c in req("GET", "/v1/schema").get("classes", [])]
    if cls in names:
        return
    try:
        req("POST", "/v1/schema", {
            "class": cls, "vectorizer": "none",
            "properties": [{"name": p, "dataType": [t]} for p, t in props],
            "shardingConfig": {"desiredCount": shards},
            "replicationConfig": {"factor": factor},
        })
    except urllib.error.HTTPError as e:
        if e.code != 422:  # 422: created meanwhile by a parallel loader
            raise


def batch(objs, consistency="ALL"):
    res = req("POST", f"/v1/batch/objects?consistency_level={consistency}",
              {"objects": objs}, timeout=120)
    errs = [o["result"]["errors"] for o in res if o.get("result", {}).get("errors")]
    if errs:
        raise RuntimeError(errs[0])


def count(cls, where=""):
    w = f"(where:{where})" if where else ""
    return gql(f"{{Aggregate{{{cls}{w}{{meta{{count}}}}}}}}")["Aggregate"][cls][0]["meta"]["count"]


def vec(dim, seed=None):
    r = random.Random(seed) if seed is not None else random
    return [r.random() for _ in range(dim)]


cmd = sys.argv[2]
if cmd == "seed":
    ensure("BackupTest", [("name", "text")], shards=1, factor=3)
    batch([{"class": "BackupTest", "id": oid("BackupTest", i),
            "properties": {"name": n}, "vector": [0.1 * i, 0.2, 0.3, 0.4]}
           for i, n in enumerate(["alpha", "beta", "gamma"], 1)])
    print("seeded", count("BackupTest"))
elif cmd == "check-seed":
    res = gql("{Get{BackupTest(limit:10){name}}}")["Get"]["BackupTest"]
    names = sorted(o["name"] for o in res)
    print("BackupTest:", names)
    sys.exit(0 if names == ["alpha", "beta", "gamma"] else 1)
elif cmd == "write":
    while True:
        try:
            req("GET", "/v1/.well-known/ready", timeout=5)
            ensure("Stress", [("seq", "int")], shards=3, factor=1)
            break
        except Exception as e:
            print("waiting for weaviate:", e, flush=True); time.sleep(5)
    agg = gql("{Aggregate{Stress{seq{maximum}}}}")["Aggregate"]["Stress"][0]["seq"]["maximum"]
    n = int(agg or 0)
    print("starting after seq", n, flush=True)
    while True:
        objs = [{"class": "Stress", "id": oid("Stress", n + i), "properties": {"seq": n + i},
                 "vector": vec(16, n + i)} for i in range(1, 51)]
        try:
            batch(objs, consistency="ONE")
            n += 50
            print("ACK", n, flush=True)
        except Exception as e:
            print("ERR", str(e)[:200], flush=True); time.sleep(2)
        time.sleep(0.2)
elif cmd == "check-stress":
    ack = int(sys.argv[3])
    total = count("Stress")
    mx = gql("{Aggregate{Stress{seq{maximum}}}}")["Aggregate"]["Stress"][0]["seq"]["maximum"] or 0
    mx = int(mx)
    ok = total == mx and mx >= ack
    # The vector of seq k is vec(16, k). An object restored without its vector (an HNSW
    # commit log that did not reach the disk) is not found by a nearVector search.
    # 50 random objects, plus the newest 200: the newest are the ones a snapshot of a
    # running Weaviate can catch before their vector reached the disk.
    sample = sorted(set([1] + random.sample(range(1, mx + 1), min(50, mx))
                        + list(range(max(1, mx - 199), mx + 1)))) if mx else []
    missing = []
    for k in sample:
        v = json.dumps(vec(16, k))
        hit = gql(f"{{Get{{Stress(nearVector:{{vector:{v}}},limit:1){{seq}}}}}}")["Get"]["Stress"]
        if not hit or hit[0]["seq"] != k:
            missing.append(k)
    ok = ok and not missing
    print(f"Stress count={total} max_seq={mx} ack_before_snapshot={ack} "
          f"vector_search_misses={len(missing)}/{len(sample)} {missing[:3]}..{missing[-3:]} -> {'OK' if ok else 'FAIL'}")
    sys.exit(0 if ok else 1)
elif cmd in ("load", "update"):
    dim = int(sys.argv[5]) if len(sys.argv) > 5 else 128
    ensure("Bench", [("n", "int"), ("text", "text")], shards=3, factor=1)
    if cmd == "load":
        first, cnt = int(sys.argv[3]), int(sys.argv[4])
        ids = list(range(first, first + cnt))
    else:
        cnt, maxid = int(sys.argv[3]), int(sys.argv[4])
        ids = random.sample(range(1, maxid + 1), cnt)
    t0 = time.time()
    for i in range(0, len(ids), 500):
        chunk = ids[i:i + 500]
        objs = [{"class": "Bench", "id": oid("Bench", k),
                 "properties": {"n": k, "text": "%032x" % random.getrandbits(128)},
                 "vector": vec(dim)} for k in chunk]
        for attempt in range(5):
            try:
                batch(objs, consistency="ONE"); break
            except Exception as e:
                print("retry", attempt, str(e)[:200], flush=True); time.sleep(5)
        else:
            sys.exit("batch failed 5 times")
        if (i // 500) % 40 == 0:
            print(f"{cmd} {i + len(chunk)}/{len(ids)} {time.time() - t0:.0f}s", flush=True)
    print(f"{cmd} done: {len(ids)} objects in {time.time() - t0:.0f}s")
elif cmd == "counts":
    for c in req("GET", "/v1/schema").get("classes", []):
        print(c["class"], count(c["class"]))
else:
    sys.exit(__doc__)
