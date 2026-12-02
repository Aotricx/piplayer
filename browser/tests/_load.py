"""Import the extension-less scripts in ../bin as modules."""
import importlib.machinery
import importlib.util
import os

BIN = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bin")
if not os.path.isdir(BIN):                       # installed layout: /opt/piplayer/browser/{bin,tests}
    BIN = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bin")


def load(name):
    path = os.path.join(BIN, name)
    loader = importlib.machinery.SourceFileLoader(name.replace("-", "_"), path)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod
