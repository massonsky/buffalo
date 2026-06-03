"""Buffalo proto compilation rules for Bazel.

Provides two integration modes:

1. buffalo_proto_compile — hermetic Bazel rule
   Compiles proto files within the Bazel sandbox.
   Output is a tree artifact in bazel-out/.
   Downstream targets depend on this rule's output.

2. buffalo_proto_gen — source-tree generation macro
   Creates a `bazel run` target that invokes Buffalo in the workspace root.
   Generated code goes into the source tree (generated/ by default).
   Use this for development workflows.
"""

load("@rules_python//python:defs.bzl", "py_binary")

# ── Providers ─────────────────────────────────────────────────────────────────

BuffaloProtoInfo = provider(
    doc = "Information about Buffalo proto compilation output.",
    fields = {
        "generated_dir": "Tree artifact with generated source files.",
        "languages": "List of languages that were generated.",
        "proto_srcs": "Original proto source files.",
    },
)

def _sh_quote(value):
    return "'{}'".format(value.replace("'", "'\\''"))

_TONIC_014_REPLACEMENTS = [
    "tonic::body::BoxBody=tonic::body::Body",
    "tonic::codec::ProstCodec=tonic_prost::ProstCodec",
    "empty_body()=tonic::body::Body::empty()",
]

# ── buffalo_proto_compile (hermetic rule) ─────────────────────────────────────

def _buffalo_proto_compile_impl(ctx):
    output_dir = ctx.actions.declare_directory(ctx.attr.out)
    is_windows = ctx.configuration.host_path_separator == ";"
    helper_rel = ctx.file._config_output_reader.short_path
    staged_inputs = []
    if ctx.file.config:
        staged_inputs.append(ctx.file.config)
    staged_inputs.extend(ctx.files.srcs)
    staged_inputs.extend(ctx.files.deps)

    tool_files = [
        (ctx.file.buffalo, ctx.file.buffalo.basename),
        (ctx.file.protoc, ctx.file.protoc.basename),
        (ctx.file.protoc_gen_go, ctx.file.protoc_gen_go.basename),
        (ctx.file.protoc_gen_go_grpc, ctx.file.protoc_gen_go_grpc.basename),
    ]
    if ctx.file.protoc_gen_grpc_python:
        tool_files.append((ctx.file.protoc_gen_grpc_python, ctx.file.protoc_gen_grpc_python.basename))
    # Rust plugins may come from rules_rust crate_universe which names the
    # binary `<crate>__<bin>(.exe)` (e.g. `protoc-gen-prost__protoc-gen-prost`).
    # protoc resolves plugins by the canonical `protoc-gen-<lang>(.exe)` name,
    # so we always stage them under that exact name regardless of the source
    # repository's naming convention.
    plugin_ext = ".exe" if is_windows else ""
    rust_enabled = "rust" in ctx.attr.languages
    if rust_enabled and ctx.file.protoc_gen_prost:
        tool_files.append((ctx.file.protoc_gen_prost, "protoc-gen-prost" + plugin_ext))
    if rust_enabled and ctx.file.protoc_gen_tonic:
        tool_files.append((ctx.file.protoc_gen_tonic, "protoc-gen-tonic" + plugin_ext))
    if ctx.file.protoc_gen_ts_proto:
        tool_files.append((ctx.file.protoc_gen_ts_proto, ctx.file.protoc_gen_ts_proto.basename))
    if ctx.file.python_shim:
        # Stage the python shim under PATH as `python` (and `python3` on POSIX)
        # so buffalo's hard-coded `exec.Command("python", ...)` resolves to the
        # hermetic interpreter wrapper instead of any host Python.
        py_basename = "python.bat" if is_windows else "python"
        tool_files.append((ctx.file.python_shim, py_basename))

    command_parts = [
        "buffalo",
        "build",
        "--skip-system-check",
        "--skip-lock",
    ]

    if ctx.file.config:
        command_parts.extend(["--config", ctx.file.config.short_path])

    if not (ctx.attr.respect_config_output and ctx.file.config):
        command_parts.extend(["-o", output_dir.path])

    for lang in ctx.attr.languages:
        command_parts.extend(["-l", lang])

    for p in ctx.attr.proto_paths:
        command_parts.extend(["-p", p])

    for p in ctx.attr.import_paths:
        command_parts.extend(["-I", p])

    if ctx.attr.verbose:
        command_parts.append("--verbose")

    wrapper_ext = ".bat" if is_windows else ".sh"
    wrapper = ctx.actions.declare_file(ctx.label.name + "_buffalo" + wrapper_ext)

    if is_windows:
        normalized = [part.replace("/", "\\") for part in command_parts]
        quoted = []
        for index, part in enumerate(normalized):
            needs_quote = (
                index == 0 or
                part.startswith(".") or
                "\\" in part or
                "/" in part or
                ":" in part or
                " " in part
            )
            quoted.append("\"{}\"".format(part) if needs_quote else part)
        for index, part in enumerate(normalized):
            if part == "-o" and index + 1 < len(normalized):
                out_part = normalized[index + 1]
                if not (":" in out_part or out_part.startswith("\\")):
                    quoted[index + 1] = "\"%EXECROOT%\\{}\"".format(out_part)
        stage_setup = [
            "@echo off\r\n",
            "setlocal\r\n",
            "set \"EXECROOT=%CD%\"\r\n",
            "set \"CONFIG_OUTPUT={}\"\r\n".format(ctx.attr.out.replace("/", "\\")),
            "set \"STAGE=%TEMP%\\buffalo_{}_%RANDOM%\"\r\n".format(ctx.label.name),
            "set \"TOOLS=%STAGE%\\_buffalo_tools\"\r\n",
            "if exist \"%STAGE%\" rmdir /s /q \"%STAGE%\"\r\n",
            "mkdir \"%STAGE%\"\r\n",
            "mkdir \"%TOOLS%\"\r\n",
        ]
        for staged_file in staged_inputs:
            rel = staged_file.short_path.replace("/", "\\")
            src = staged_file.path.replace("/", "\\")
            if "\\" in rel:
                parent = rel.rsplit("\\", 1)[0]
                stage_setup.append("if not exist \"%STAGE%\\{}\" mkdir \"%STAGE%\\{}\"\r\n".format(parent, parent))
            stage_setup.append("copy /Y \"{}\" \"%STAGE%\\{}\" >nul\r\n".format(src, rel))
        for tool_file, tool_name in tool_files:
            stage_setup.append("copy /Y \"{}\" \"%TOOLS%\\{}\" >nul\r\n".format(tool_file.path.replace("/", "\\"), tool_name))
        # Stage protoc well-known include tree at STAGE\include so protoc's
        # `<exe>/../include` discovery resolves google/protobuf/*.proto.
        for inc_file in ctx.files.protoc_includes:
            src_norm = inc_file.path.replace("\\", "/")
            marker = "_protoc/include/"
            idx = src_norm.find(marker)
            if idx < 0:
                continue
            rel = src_norm[idx + len(marker):].replace("/", "\\")
            src = inc_file.path.replace("/", "\\")
            if "\\" in rel:
                parent = rel.rsplit("\\", 1)[0]
                stage_setup.append("if not exist \"%STAGE%\\include\\{}\" mkdir \"%STAGE%\\include\\{}\"\r\n".format(parent, parent))
            else:
                stage_setup.append("if not exist \"%STAGE%\\include\" mkdir \"%STAGE%\\include\"\r\n")
            stage_setup.append("copy /Y \"{}\" \"%STAGE%\\include\\{}\" >nul\r\n".format(src, rel))
        if ctx.attr.respect_config_output and ctx.file.config:
            helper_path = helper_rel.replace("/", "\\")
            stage_setup.append("for /f \"usebackq delims=\" %%i in (`py -3 \"%EXECROOT%\\{}\" \"%STAGE%\\{}\" 2^>nul`) do set \"CONFIG_OUTPUT=%%i\"\r\n".format(helper_path, ctx.file.config.short_path.replace("/", "\\")))
            stage_setup.append("if \"%CONFIG_OUTPUT%\"==\"{}\" for /f \"usebackq delims=\" %%i in (`python \"%EXECROOT%\\{}\" \"%STAGE%\\{}\" 2^>nul`) do set \"CONFIG_OUTPUT=%%i\"\r\n".format(ctx.attr.out.replace("/", "\\"), helper_path, ctx.file.config.short_path.replace("/", "\\")))
        stage_setup.append("cd /d \"%STAGE%\"\r\n")
        wrapper_content = "".join(stage_setup) + "set \"PATH=%TOOLS%;%PATH%\"\r\n" + " ".join(quoted) + "\r\n"
        if ctx.attr.respect_config_output and ctx.file.config:
            declared_out = output_dir.path.replace("/", "\\")
            wrapper_content += (
                "if errorlevel 1 exit /b %errorlevel%\r\n" +
                "if not exist \"%STAGE%\\%CONFIG_OUTPUT%\" (echo Buffalo output directory not found: %CONFIG_OUTPUT% & exit /b 1)\r\n" +
                "if exist \"%EXECROOT%\\{}\" rmdir /s /q \"%EXECROOT%\\{}\"\r\n".format(declared_out, declared_out) +
                "mkdir \"%EXECROOT%\\{}\"\r\n".format(declared_out) +
                "xcopy /E /I /Y \"%STAGE%\\%CONFIG_OUTPUT%\\*\" \"%EXECROOT%\\{}\\\" >nul\r\n".format(declared_out) +
                "if errorlevel 2 exit /b %errorlevel%\r\n"
            )
    else:
        quoted = ["'{}'".format(part.replace("'", "'\\''")) for part in command_parts]
        for index, part in enumerate(command_parts):
            if part == "-o" and index + 1 < len(command_parts):
                out_part = command_parts[index + 1]
                if not out_part.startswith("/"):
                    quoted[index + 1] = '"$EXECROOT"/{}'.format(_sh_quote(out_part))
        stage_setup = [
            "#!/usr/bin/env sh\n",
            "set -eu\n",
            "EXECROOT=$PWD\n",
            "CONFIG_OUTPUT='{}'\n".format(ctx.attr.out.replace("'", "'\\''")),
            "STAGE=$(mktemp -d 2>/dev/null || mktemp -d -t buffalo)\n",
            "TOOLS=\"$STAGE\"/_buffalo_tools\n",
            "trap 'rm -rf \"$STAGE\"' EXIT\n",
            "mkdir -p \"$TOOLS\"\n",
        ]
        for staged_file in staged_inputs:
            rel = staged_file.short_path
            src = _sh_quote(staged_file.path)
            if "/" in rel:
                parent = _sh_quote(rel.rsplit("/", 1)[0])
                stage_setup.append("mkdir -p \"$STAGE\"/{}\n".format(parent))
            stage_setup.append("cp {} \"$STAGE\"/{}\n".format(src, _sh_quote(rel)))
        for tool_file, tool_name in tool_files:
            stage_setup.append("cp {} \"$TOOLS\"/{}\n".format(_sh_quote(tool_file.path), _sh_quote(tool_name)))
            stage_setup.append("chmod +x \"$TOOLS\"/{}\n".format(_sh_quote(tool_name)))
        for inc_file in ctx.files.protoc_includes:
            src_norm = inc_file.path.replace("\\", "/")
            marker = "_protoc/include/"
            idx = src_norm.find(marker)
            if idx < 0:
                continue
            rel = src_norm[idx + len(marker):]
            src = _sh_quote(inc_file.path)
            if "/" in rel:
                parent = _sh_quote(rel.rsplit("/", 1)[0])
                stage_setup.append("mkdir -p \"$STAGE\"/include/{}\n".format(parent))
            else:
                stage_setup.append("mkdir -p \"$STAGE\"/include\n")
            stage_setup.append("cp {} \"$STAGE\"/include/{}\n".format(src, _sh_quote(rel)))
        if ctx.attr.respect_config_output and ctx.file.config:
            helper_path = _sh_quote(helper_rel)
            config_rel = _sh_quote(ctx.file.config.short_path)
            stage_setup.append("if command -v python3 >/dev/null 2>&1; then CONFIG_OUTPUT=$(python3 \"$EXECROOT\"/{} \"$STAGE\"/{} 2>/dev/null || printf '%s' \"$CONFIG_OUTPUT\"); elif command -v python >/dev/null 2>&1; then CONFIG_OUTPUT=$(python \"$EXECROOT\"/{} \"$STAGE\"/{} 2>/dev/null || printf '%s' \"$CONFIG_OUTPUT\"); fi\n".format(helper_path, config_rel, helper_path, config_rel))
        stage_setup.append("cd \"$STAGE\"\n")
        wrapper_content = "".join(stage_setup) + "export PATH=\"$TOOLS:$PATH\"\n" + " ".join(quoted) + "\n"
        if ctx.attr.respect_config_output and ctx.file.config:
            declared_out = _sh_quote(output_dir.path)
            wrapper_content += (
                "src_dir=\"$STAGE\"/\"$CONFIG_OUTPUT\"\n" +
                "[ -d \"$src_dir\" ] || { echo \"Buffalo output directory not found: $CONFIG_OUTPUT\"; exit 1; }\n" +
                "rm -rf \"$EXECROOT\"/{}\n".format(declared_out) +
                "mkdir -p \"$EXECROOT\"/{}\n".format(declared_out) +
                "cp -R \"$src_dir\"/. \"$EXECROOT\"/{}/\n".format(declared_out)
            )

    ctx.actions.write(
        output = wrapper,
        content = wrapper_content,
        is_executable = True,
    )

    # Collect all inputs
    inputs = list(ctx.files.srcs)
    if ctx.file.buffalo:
        inputs.append(ctx.file.buffalo)
    if ctx.file.protoc:
        inputs.append(ctx.file.protoc)
    if ctx.file.protoc_gen_go:
        inputs.append(ctx.file.protoc_gen_go)
    if ctx.file.protoc_gen_go_grpc:
        inputs.append(ctx.file.protoc_gen_go_grpc)
    if ctx.file.protoc_gen_grpc_python:
        inputs.append(ctx.file.protoc_gen_grpc_python)
    if rust_enabled and ctx.file.protoc_gen_prost:
        inputs.append(ctx.file.protoc_gen_prost)
    if rust_enabled and ctx.file.protoc_gen_tonic:
        inputs.append(ctx.file.protoc_gen_tonic)
    if ctx.file.protoc_gen_ts_proto:
        inputs.append(ctx.file.protoc_gen_ts_proto)
    if ctx.file.python_shim:
        inputs.append(ctx.file.python_shim)
    inputs.extend(ctx.files.protoc_includes)
    if ctx.file.config:
        inputs.append(ctx.file.config)
    if ctx.file._config_output_reader:
        inputs.append(ctx.file._config_output_reader)
    inputs.extend(ctx.files.deps)
    inputs.append(wrapper)

    ctx.actions.run(
        outputs = [output_dir],
        inputs = inputs,
        executable = wrapper,
        mnemonic = "BuffaloCompile",
        progress_message = "Buffalo: compiling %d proto files [%s]" % (
            len(ctx.files.srcs),
            ", ".join(ctx.attr.languages),
        ),
        use_default_shell_env = True,
    )

    return [
        DefaultInfo(files = depset([output_dir])),
        BuffaloProtoInfo(
            generated_dir = output_dir,
            languages = ctx.attr.languages,
            proto_srcs = ctx.files.srcs,
        ),
    ]

buffalo_proto_compile = rule(
    implementation = _buffalo_proto_compile_impl,
    attrs = {
        "srcs": attr.label_list(
            allow_files = [".proto"],
            mandatory = True,
            doc = "Proto source files to compile.",
        ),
        "config": attr.label(
            allow_single_file = [".yaml", ".yml"],
            doc = "Buffalo configuration file (buffalo.yaml).",
        ),
        "buffalo": attr.label(
            allow_single_file = True,
            default = Label("@buffalo_toolchain//:buffalo_bin"),
            doc = "Optional explicit path to the Buffalo binary file.",
        ),
        "protoc": attr.label(
            allow_single_file = True,
            default = Label("@buffalo_toolchain//:protoc_bin"),
            doc = "Path to the protoc binary file.",
        ),
        "protoc_gen_go": attr.label(
            allow_single_file = True,
            default = Label("@buffalo_toolchain//:protoc_gen_go_bin"),
            doc = "Path to the protoc-gen-go plugin binary file.",
        ),
        "protoc_gen_go_grpc": attr.label(
            allow_single_file = True,
            default = Label("@buffalo_toolchain//:protoc_gen_go_grpc_bin"),
            doc = "Path to the protoc-gen-go-grpc plugin binary file.",
        ),
        "protoc_gen_grpc_python": attr.label(
            allow_single_file = True,
            default = Label("@buffalo_toolchain//:protoc_gen_grpc_python_bin"),
            doc = "Path to the protoc-gen-grpc_python plugin binary file (optional in non-strict mode).",
        ),
        "protoc_gen_prost": attr.label(
            allow_single_file = True,
            default = Label("@buffalo_rust_plugins//:protoc-gen-prost__protoc-gen-prost"),
            doc = "Path to the protoc-gen-prost plugin binary file. Defaults to the crate_universe binary wired by rules_buffalo.",
        ),
        "protoc_gen_tonic": attr.label(
            allow_single_file = True,
            default = Label("@buffalo_rust_plugins//:protoc-gen-tonic__protoc-gen-tonic"),
            doc = "Path to the protoc-gen-tonic plugin binary file. Defaults to the crate_universe binary wired by rules_buffalo.",
        ),
        "protoc_gen_ts_proto": attr.label(
            allow_single_file = True,
            default = Label("@buffalo_toolchain//:protoc_gen_ts_proto_bin"),
            doc = "Path to the protoc-gen-ts_proto plugin binary file. Functional only when buffalo.typescript() is enabled.",
        ),
        "python_shim": attr.label(
            allow_single_file = True,
            default = Label("@buffalo_toolchain//:python_shim_bin"),
            doc = "Path to the python shim that bridges hermetic CPython + grpcio-tools site-packages. " +
                  "Staged into the sandbox PATH so buffalo's `python -m grpc_tools.protoc` invocation works without host Python.",
        ),
        "protoc_includes": attr.label(
            default = Label("@buffalo_toolchain//:protoc_includes"),
            allow_files = True,
            doc = "Well-known proto descriptors (google/protobuf/*.proto) bundled with the protoc release. " +
                  "Staged next to protoc.exe inside the sandbox so `<exe>/../include` discovery resolves them hermetically.",
        ),
        "languages": attr.string_list(
            default = ["go", "python", "rust"],
            doc = "Target languages for code generation.",
        ),
        "proto_paths": attr.string_list(
            default = ["proto"],
            doc = "Directories to search for proto imports.",
        ),
        "import_paths": attr.string_list(
            default = [],
            doc = "Additional import-only directories passed to Buffalo via -I.",
        ),
        "deps": attr.label_list(
            allow_files = True,
            doc = "Additional proto file dependencies (e.g., third-party protos).",
        ),
        "out": attr.string(
            default = "generated",
            doc = "Output directory name (becomes a tree artifact). Keep this aligned with output.base_dir in buffalo.yaml.",
        ),
        "respect_config_output": attr.bool(
            default = True,
            doc = "When true and config is provided, Buffalo writes into output.base_dir from buffalo.yaml and the rule copies that directory into the declared Bazel output tree.",
        ),
        "verbose": attr.bool(
            default = False,
            doc = "Enable verbose Buffalo output.",
        ),
        "_config_output_reader": attr.label(
            allow_single_file = [".py"],
            default = Label("//buffalo:config_output_dir.py"),
        ),
    },
    doc = """Compiles proto files using Buffalo.

Produces a tree artifact containing generated source code for the
specified languages. Keep `out` aligned with `output.base_dir` in
`buffalo.yaml` so Bazel's final output directory has the same name
as the Buffalo config output directory. The default matches the
`buffalo init` default: `output.base_dir: ./generated`.

Example:
    buffalo_proto_compile(
        name = "proto_gen",
        srcs = glob(["proto/**/*.proto"]),
        config = "buffalo.yaml",
        languages = ["go", "rust", "python"],
    )
""",
)

# ── buffalo_proto_gen (source-tree run target) ────────────────────────────────

def buffalo_proto_gen(
    name,
    srcs = None,
    config = "buffalo.yaml",
    languages = [],
    proto_paths = [],
    import_paths = [],
    deps = [],
    out = "generated",
    copy_from_bazel_bin = None,
    compile_target = None,
    compile_out = None,
    postprocess_replacements = [],
    tonic_version = None,
    extra_args = [],
    visibility = None,
    **kwargs):
    """Creates a `bazel run` target that invokes Buffalo in the workspace root.

    By default, when `srcs` are provided, this macro creates a hermetic
    `buffalo_proto_compile` target and `bazel run` copies its Bazel output into
    the source tree path configured by `output.base_dir` in `buffalo.yaml`.
    Without `srcs` or `compile_target`, it falls back to invoking `buffalo build`
    from PATH for compatibility with older BUILD files.

    Generated code goes into the source tree (e.g., generated/).
    Useful for development workflows where downstream targets
    reference files in the source tree.

    Usage:
        bazel run //:buffalo_gen
        bazel run //:buffalo_gen -- --verbose

    Args:
        name: Target name.
        srcs: Proto sources. When set, a private `<name>_compile` target is created.
        config: Path to buffalo.yaml (relative to workspace root).
        languages: List of target languages (e.g., ["go", "rust"]).
        proto_paths: Directories to search for proto imports.
        import_paths: Additional import-only directories passed to Buffalo via -I.
        deps: Additional proto file dependencies for the compile target.
        out: Bazel tree artifact name for the generated compile target.
        copy_from_bazel_bin: Force copy mode. Defaults to true when `srcs` or
            `compile_target` is set.
        compile_target: Existing compile target to build before copying.
        compile_out: Path under bazel-bin to copy from. Defaults to the package
            path plus `out`.
        postprocess_replacements: Optional copy-mode byte replacements expressed
            as `from=to` strings and applied before comparing/writing files.
        tonic_version: Optional Rust tonic compatibility mode. Currently
            supports `"0.14"`.
        extra_args: Additional CLI arguments for `buffalo build`.
        visibility: Bazel visibility.
    """
    if copy_from_bazel_bin == None:
        copy_from_bazel_bin = srcs != None or compile_target != None

    if srcs != None and compile_target != None:
        fail("buffalo_proto_gen: use either srcs or compile_target, not both")

    replacements = list(postprocess_replacements)
    if tonic_version != None:
        if tonic_version != "0.14":
            fail("buffalo_proto_gen: tonic_version currently supports only \"0.14\"")
        replacements.extend(_TONIC_014_REPLACEMENTS)
    if replacements and not copy_from_bazel_bin:
        fail("buffalo_proto_gen: postprocess replacements require copy_from_bazel_bin mode")
    for replacement in replacements:
        if type(replacement) != "string":
            fail("buffalo_proto_gen: postprocess_replacements entries must be strings")
        if replacement.find("=") < 0:
            fail("buffalo_proto_gen: postprocess_replacements entries must use from=to syntax")

    package_name = native.package_name()
    if compile_out == None:
        compile_out = out if package_name == "" else package_name + "/" + out

    if srcs != None:
        compile_name = name + "_compile"
        compile_tags = kwargs.get("tags", [])
        buffalo_proto_compile(
            name = compile_name,
            srcs = srcs,
            config = config,
            languages = languages,
            proto_paths = proto_paths,
            import_paths = import_paths,
            deps = deps,
            out = out,
            tags = compile_tags,
            visibility = ["//visibility:private"],
        )
        compile_target = "//{}:{}".format(package_name, compile_name) if package_name else "//:{}".format(compile_name)

    args = ["--config", config]
    if copy_from_bazel_bin:
        args.extend(["--copy-from-bazel-bin", compile_out])
        if compile_target:
            args.extend(["--build-target", compile_target])
        for replacement in replacements:
            args.extend(["--postprocess-replacement", replacement])
    for lang in languages:
        args.extend(["-l", lang])
    for p in proto_paths:
        args.extend(["-p", p])
    for p in import_paths:
        args.extend(["-I", p])
    args.extend(extra_args)

    data = list(kwargs.pop("data", []))
    if compile_target:
        data.append(compile_target)

    py_binary(
        name = name,
        srcs = [Label("//buffalo:gen_runner.py")],
        main = Label("//buffalo:gen_runner.py"),
        args = args,
        data = data,
        visibility = visibility,
        **kwargs
    )
