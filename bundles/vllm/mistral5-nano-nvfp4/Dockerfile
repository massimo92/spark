# Official vLLM project image (nightly of 2026-12-31, commit c314ea5e6cf0).
FROM vllm/vllm-openai@sha256:4d78546766722235b0869b5e0132bd6e9a8dc5f2ee4469e7af2857a392fa5b20

COPY patches/mistral5-online-nvfp4.patch /tmp/mistral5-patches/
COPY initialize.py /opt/spark/initialize.py

RUN set -eux; \
    test "$VLLM_BUILD_COMMIT" = c314ea5e6cf09bdc389a86412c08f918126a1fa3; \
    echo "96cd11e755079804264f8c6f05f90db647aa7f8b732fd2043807ab8d4ededce4  /tmp/mistral5-patches/mistral5-online-nvfp4.patch" | sha256sum -c -; \
    SITE=$(python3 -c 'import importlib.util, os; print(os.path.dirname(os.path.dirname(importlib.util.find_spec("vllm").origin)))'); \
    patch --batch --forward --fuzz=0 -p1 -d "$SITE" < /tmp/mistral5-patches/mistral5-online-nvfp4.patch; \
    python3 -m py_compile "$SITE"/vllm/models/mistral/mistral5/quant_config.py "$SITE"/vllm/models/mistral/mistral5/nvidia/model.py "$SITE"/vllm/models/mistral/mistral5/nvidia/gdp.py "$SITE"/vllm/models/mistral/mistral5/nvidia/mtp.py; \
    rm -rf /tmp/mistral5-patches

ENTRYPOINT []
