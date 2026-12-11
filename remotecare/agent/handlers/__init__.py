"""Feature handlers.  Each module exposes register(agent)."""


def register_all(agent) -> None:
    from . import files, processes, screen, shell, system
    for mod in (system, processes, files, shell, screen):
        mod.register(agent)
