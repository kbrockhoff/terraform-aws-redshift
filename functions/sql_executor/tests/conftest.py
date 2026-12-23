import os
import sys

# Make the function's modules importable as top-level modules, as they are in the Lambda runtime.
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")
