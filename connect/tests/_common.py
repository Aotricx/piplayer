import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "bin"), os.path.join(HERE, "..")]  # repo layout, installed layout

JPEG = b"\xff\xd8\xff\xe0" + bytes(range(256)) * 20 + b"\xff\xd9"
PNG = b"\x89PNG\r\n\x1a\n" + b"\x00" * 64


def fetcher(mapping):
    """fake fetch(url) -> bytes|None, recording calls"""
    calls = []

    def f(url):
        calls.append(url)
        return mapping.get(url)
    f.calls = calls
    return f
