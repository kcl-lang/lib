import .helper

schema App:
    name: str
    replicas: int

    check:
        replicas <= helper.max_replicas
