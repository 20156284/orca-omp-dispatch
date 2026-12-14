"""Local dispatch telemetry. Never persist prompts, identifiers of accounts or credentials."""
import fcntl, json, os, time
from pathlib import Path


ledger = Path.home()/'.omp/agent/dispatch-usage.jsonl'

def record(row,path=None):
    with os.fdopen(os.open(path or ledger,os.O_APPEND|os.O_WRONLY|os.O_CREAT,0o600),'a') as stream:
        fcntl.flock(stream,fcntl.LOCK_EX)
        stream.write(json.dumps(dict(row,at=time.time()),ensure_ascii=False)+'\n')
        stream.flush()
