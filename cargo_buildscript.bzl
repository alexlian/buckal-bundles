# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is dual-licensed under either the MIT license found in the
# LICENSE-MIT file in the root directory of this source tree or the Apache
# License, Version 2.0 found in the LICENSE-APACHE file in the root directory
# of this source tree. You may select, at your option, one of the
# above-listed licenses.

# Cargo build script runner compatible with Reindeer-generated targets.
#
# Use this reindeer.toml configuration to refer to this rule:
#
#     [buck]
#     buckfile_imports = """
#     load("@prelude//rust:cargo_buildscript.bzl", "buildscript_run")
#     """
#
#     # optional (this matches the default rule name):
#     buildscript_genrule = "buildscript_run"
#

load("@buckal//:buildscript_error.bzl", "buildscript_error_handler")
load("@prelude//cxx:cxx_toolchain_types.bzl", "CxxToolchainInfo")
load(
    "@prelude//cxx:preprocessor.bzl",
    "cxx_inherited_preprocessor_infos",
    "cxx_merge_cpreprocessors",
)
load("@prelude//cxx:target_sdk_version.bzl", "get_target_triple")
load("@prelude//decls:common.bzl", "buck")
load("@prelude//decls:toolchains_common.bzl", "toolchains_common")
load("@prelude//linking:link_info.bzl", "LinkInfosTSet", "LinkStrategy", "MergedLinkInfo")
load("@prelude//os_lookup:defs.bzl", "Os", "OsLookup", "ScriptLanguage")
load("@prelude//rust:rust_toolchain.bzl", "RustToolchainInfo")
load("@prelude//rust:targets.bzl", "targets")
load("@prelude//rust/tools:attrs.bzl", "RustInternalToolsInfo")
load("@prelude//rust/buildscript:buildscript_platform.bzl", "transition_alias")
load("@prelude//utils:cmd_script.bzl", "cmd_script")
load("@prelude//utils:selects.bzl", "selects")
load("@prelude//rust:build.bzl", "dependency_args")
load("@prelude//rust:build_params.bzl", "MetadataKind")
load(
    "@prelude//rust:cargo_package.bzl",
    "apply_platform_attrs",
    "get_reindeer_platform_names",
    "get_reindeer_platforms",
)
load("@prelude//rust:dep_context.bzl", "DepCollectionContext")
load(
    "@prelude//rust:link_info.bzl",
    "DEFAULT_STATIC_LINK_STRATEGY",
    "RustProcMacroPlugin",
    "gather_explicit_sysroot_deps",
    "resolve_crate_deps",
    "resolve_rust_deps_inner",
)
load("@prelude//rust:rust_toolchain.bzl", "PanicRuntime")

def _make_rustc_shim(ctx: AnalysisContext, cwd: Artifact) -> cmd_args:
    # Build scripts expect to receive a `rustc` which "just works." However,
    # our rustc sometimes has no sysroot available, so we need to make a shim
    # which supplies the sysroot deps if necessary
    toolchain_info = ctx.attrs._rust_toolchain[RustToolchainInfo]
    explicit_sysroot_deps = toolchain_info.explicit_sysroot_deps
    if explicit_sysroot_deps:
        dep_ctx = DepCollectionContext(
            advanced_unstable_linking = False,
            include_doc_deps = False,
            is_proc_macro = False,
            explicit_sysroot_deps = explicit_sysroot_deps,
            panic_runtime = PanicRuntime("unwind"),  # not actually used
        )
        deps = gather_explicit_sysroot_deps(dep_ctx)
        deps = resolve_crate_deps(ctx, resolve_rust_deps_inner(deps))
        dep_args, _ = dependency_args(
            ctx = ctx,
            internal_tools_info = ctx.attrs._rust_internal_tools_toolchain[RustInternalToolsInfo],
            transitive_dependency_dirs = set(),
            toolchain_info = toolchain_info,
            crate_deps = deps,
            subdir = "any",
            dep_link_strategy = DEFAULT_STATIC_LINK_STRATEGY,
            dep_metadata_kind = MetadataKind("full"),
            has_content_based_path = False,
            # The build script only probes the compiler with what it is given here.
            sources = False,
        )

        null_path = "nul" if ctx.attrs._exec_os_type[OsLookup].os == Os("windows") else "/dev/null"
        dep_args = cmd_args("--sysroot=" + null_path, "-Zunstable-options", dep_args, relative_to = cwd)
        dep_file, _ = ctx.actions.write("rustc_dep_file", dep_args, allow_args = True, has_content_based_path = False)
        sysroot_args = cmd_args("@", dep_file, delimiter = "", hidden = dep_args)
    else:
        sysroot_args = cmd_args()

    # *BUCKAL-ONLY* On a Windows exec host the shim is a `.bat`, and cmd.exe
    # parses a `/` in the command name as a switch: a relative, artifact-backed
    # compiler (`../../toolchains/.../rustc.exe`) runs as `..` and fails with
    # "'..' is not recognized". A bare `rustc` off PATH never shows it, which is
    # why only a hermetic toolchain on a Windows host reaches this.
    compiler = cmd_args(toolchain_info.compiler, relative_to = cwd)
    if ctx.attrs._exec_os_type[OsLookup].os == Os("windows"):
        compiler = cmd_args(compiler, replace_regex = ("/", "\\\\"))
    shim = cmd_script(
        actions = ctx.actions,
        name = "__rustc_shim",
        cmd = cmd_args(compiler, cmd_args(sysroot_args, relative_to = cwd)),
        language = ctx.attrs._exec_os_type[OsLookup].script,
        # Build scripts pass the toolchain's `rustc_flags` back to this rustc in
        # `CARGO_ENCODED_RUSTFLAGS`, and those flags may need unstable functionality.
        env = {"RUSTC_BOOTSTRAP": "1"} if toolchain_info.nightly_features else {},
        has_content_based_path = False,
    )

    return _native_script_path(ctx, cmd_args(shim, relative_to = cwd))

def _make_cc_shim(ctx: AnalysisContext, name: str, cmd: cmd_args) -> cmd_args:
    """
    Wrap cmd, which can contain relative paths to executables and various
    resources, in a script that can be invoked from any directory.

    Different crates' build scripts run $CC from inside of $OUT_DIR, or from
    /tmp, not necessarily only from the directory that Buck gives to the build
    script execution. Also they pass arguments to $CC which are relative to the
    directory they chose to run it in.

    For a cmd like this:

        buck-out/v2/art/fbcode/tools/build/buck/wrappers/__fbcc__/0cdd64957fa390c4/fbcc \
        -resource-dir \
        fbcode/third-party-buck/platform010/build/llvm-fb/21/lib/clang/stable \
        -Bfbcode/third-party-buck/platform010/build/binutils/x86_64-facebook-linux/bin

    we use `absolute_prefix` to insert a recognizable marker `${..}/` in front
    of every argument that is a path. The markers are later substituted with an
    appropriate value after learning the buildscript-selected working directory.

        python3 \
        fbcode/buck2/prelude/rust/tools/from_any_dir.py \
        --cwd=/re_cwd/buck-out/v2/art/fbsource/eef091ffd45259ca/third-party/rust/vendor/gmp-mpfr-sys/__1-build-script-run__/cwd \
        ${..}/buck-out/v2/art/fbcode/tools/build/buck/wrappers/__fbcc__/0cdd64957fa390c4/fbcc \
        -resource-dir \
        ${..}/fbcode/third-party-buck/platform010/build/llvm-fb/21/lib/clang/stable \
        -B${..}/fbcode/third-party-buck/platform010/build/binutils/x86_64-facebook-linux/bin

    There are 4 categories of paths which are relative to different locations.

    1. Paths in the RunInfo of the from_any_dir tool, including the path of that
       Python program and paths in the toolchain's Python interpreter and global
       arguments to the Python interpreter. These are relative to the repo root
       and we do not prepend the marker. The wrapper script must change
       directory to the repo root before evaluating these paths.

    2. The buildscript-selected working directory. This is captured as an
       absolute path by the wrapper script and passed to from_any_dir's `--cwd`
       flag.

    3. Paths in `cmd`. We mark these for from_any_dir to rewrite relative to the
       buildscript-selected working directory. From_any_dir must change to that
       directory before evaluating these paths.

    4. Paths in the arguments passed by the build script to $CC. These are
       relative to the buildscript-selected working directory and we must have
       changed back to that directory before evaluating these paths.
    """

    internal_tools_info = ctx.attrs._rust_internal_tools_toolchain[RustInternalToolsInfo]

    language = ctx.attrs._exec_os_type[OsLookup].script
    if language == ScriptLanguage("sh"):
        script_name = "ld" if name == "__ld_shim" else "{}.sh".format(name)
        script = ctx.actions.declare_output(script_name, has_content_based_path = False)
        wrapper, _ = ctx.actions.write(
            script,
            [
                "#!/usr/bin/env bash",
                # Capture buildscript-selected working directory.
                "cc_original_dir=$(pwd)",
                # Change directory to the script's location in buck-out, then up
                # to the repo root.
                'cd -- "$(dirname -- "$(realpath "${BASH_SOURCE[0]}")")"',
                cmd_args(ctx.label.project_root, relative_to = (script, 1), format = "cd {}"),
                # Run from_any_dir.py.
                cmd_args(
                    cmd_args(
                        cmd_args(internal_tools_info.from_any_dir, quote = "shell"),
                        '--cwd="${cc_original_dir}"',
                        cmd_args(
                            "/usr/bin/env",
                            ["-u", "COMPILER_PATH"] if name == "__ld_shim" else [],
                            cmd_args(cmd, absolute_prefix = "${..}/", quote = "shell"),
                        ),
                        delimiter = " \\\n",
                    ),
                    # For linker, prepend every argument with `-Wl,`. Without this,
                    # when using Clang for the linker, arguments are intercepted
                    # by Clang instead of making it to the actual linker. Suppress
                    # the compiler driver's implicit startup objects because the
                    # original linker invocation already contains them.
                    format = '{} -nostdlib "${@/#/-Wl,}"\n' if name == "__ld_shim" else '{} "$@"\n',
                ),
            ],
            is_executable = True,
            allow_args = True,
            has_content_based_path = False,
        )
    elif language == ScriptLanguage("bat"):
        script = ctx.actions.declare_output("{}.bat".format(name), has_content_based_path = False)
        wrapper, _ = ctx.actions.write(
            script,
            [
                "@echo off",
                [
                    # Prepend every argument with `-Wl,`.
                    "setlocal enabledelayedexpansion",
                    'set "wl_args="',
                    "for %%a in (%*) do (",
                    '    set "wl_args=!wl_args! -Wl,%%~a"',
                    ")",
                ] if name == "__ld_shim" else [],
                "set cc_original_dir=%CD%",
                'cd /d "%~dp0"',
                cmd_args(ctx.label.project_root, relative_to = (script, 1), format = "cd {}"),
                cmd_args(
                    cmd_args(
                        cmd_args(internal_tools_info.from_any_dir, quote = "shell"),
                        '--cwd="%cc_original_dir%"',
                        cmd_args(cmd, absolute_prefix = "${..}\\", quote = "shell"),
                        delimiter = " ^\n  ",
                    ),
                    format = "{} !args!\n" if name == "__ld_shim" else "{} %*\n",
                ),
            ],
            is_executable = True,
            allow_args = True,
            has_content_based_path = False,
        )
    else:
        fail(language)

    return cmd_args(wrapper, hidden = [internal_tools_info.from_any_dir, cmd])

def _cargo_buildscript_impl(ctx: AnalysisContext) -> list[Provider]:
    cxx_toolchain_info = ctx.attrs._cxx_toolchain[CxxToolchainInfo]
    rust_toolchain_info = ctx.attrs._rust_toolchain[RustToolchainInfo]

    # The build script mutates this working directory. Keep it on the
    # configured-target path so concurrent configurations do not share the
    # content-based output staging directory while Buck snapshots it.
    cwd = ctx.actions.declare_output("cwd", dir = True, has_content_based_path = False)
    out_dir = ctx.actions.declare_output("OUT_DIR", dir = True, has_content_based_path = False)
    rustc_flags = ctx.actions.declare_output("rustc_flags", has_content_based_path = True)
    # *BUCKAL-ONLY* metadata environment variables for *dependent* buildscript runners to consume
    metadata = ctx.actions.declare_output("METADATA", has_content_based_path = False)

    if ctx.attrs.manifest_dir != None:
        manifest_dir = ctx.attrs.manifest_dir[DefaultInfo].default_outputs[0]
    else:
        manifest_dir = ctx.actions.symlinked_dir("manifest_dir", ctx.attrs.filegroup_for_manifest_dir, has_content_based_path = True)

    cmd = [
        ctx.attrs.runner[RunInfo],
        cmd_args("--buildscript=", ctx.attrs.buildscript[RunInfo], delimiter = ""),
        cmd_args("--rustc-cfg=", ctx.attrs.rustc_cfg[DefaultInfo].default_outputs[0], delimiter = ""),
        cmd_args("--manifest-dir=", manifest_dir, delimiter = ""),
        cmd_args("--create-cwd=", cwd.as_output(), delimiter = ""),
        cmd_args("--outfile=", rustc_flags.as_output(), delimiter = ""),
        cmd_args("--outenv=", metadata.as_output(), delimiter = ""),
    ]

    # *BUCKAL-ONLY* read environment variable source files and set them for buildscript runner
    # The files named by a dependency's metadata are hidden inputs; without
    # them a cache hit leaves that dependency's include dir unmaterialized.
    for env_src in ctx.attrs.env_srcs:
        cmd.append(cmd_args(
            "--extra-env=",
            env_src[DefaultInfo].default_outputs[0],
            delimiter = "",
            hidden = env_src[DefaultInfo].other_outputs,
        ))

    # See https://doc.rust-lang.org/cargo/reference/environment-variables.html#environment-variables-cargo-sets-for-build-scripts

    env = {}
    env["CARGO"] = "/bin/false"
    env["CARGO_PKG_NAME"] = ctx.attrs.package_name
    env["CARGO_PKG_VERSION"] = ctx.attrs.version
    env["OUT_DIR"] = out_dir.as_output()
    env["RUSTC"] = _make_rustc_shim(ctx, cwd)
    env["RUSTC_LINKER"] = "/bin/false"
    env["RUSTDOC"] = cmd_args(rust_toolchain_info.rustdoc, relative_to = cwd)
    env["RUST_BACKTRACE"] = "1"
    # Cargo sets this for build scripts, and some crates (e.g. tikv-jemalloc-sys)
    # expect it to be present. Defaulting is handled in the buildscript runner
    # (host CPU count); this config value overrides it when set.
    if ctx.attrs.num_jobs != None:
        env["NUM_JOBS"] = ctx.attrs.num_jobs

    if rust_toolchain_info.rustc_target_triple:
        env["TARGET"] = rust_toolchain_info.rustc_target_triple
    else:
        cmd.append(cmd_args("--rustc-host-tuple=", ctx.attrs.rustc_host_tuple[DefaultInfo].default_outputs[0], delimiter = ""))

    # \037 == \x1f == the magic delimiter specified in the environment variable
    # reference above.
    env["CARGO_ENCODED_RUSTFLAGS"] = cmd_args(rust_toolchain_info.rustc_flags, delimiter = "\037")

    host_triple = targets.exec_triple(ctx)
    if host_triple:
        env["HOST"] = host_triple

    for feature in ctx.attrs.features:
        upper_feature = feature.upper().replace("-", "_")
        env["CARGO_FEATURE_{}".format(upper_feature)] = "1"

    for flag in rust_toolchain_info.rustc_flags:
        if isinstance(flag, ResolvedStringWithMacros):
            flag = str(flag)[1:-1]
        if flag.startswith("-Copt-level="):
            opt_level = flag.removeprefix("-Copt-level=")
            if opt_level.isdigit():
                env["OPT_LEVEL"] = opt_level

    # C and C++ compilers for bindgen.
    #
    # *BUCKAL-ONLY* `get_target_triple` only answers for Apple SDK targets. Fall
    # back to the Rust toolchain's triple so that non-Apple cross-compilation
    # also gets a `--target=` on the C/C++ shims.
    target_triple = get_target_triple(ctx)
    if target_triple == None and rust_toolchain_info.rustc_target_triple:
        target_triple = rust_toolchain_info.rustc_target_triple

    preprocessor = cxx_merge_cpreprocessors(
        ctx.actions,
        [],
        cxx_inherited_preprocessor_infos(ctx.attrs.cxx_deps),
    )
    deps_preprocessor_flags = preprocessor.set.project_as_args("args")
    deps_tset = ctx.actions.tset(
        LinkInfosTSet,
        children = [
            dep[MergedLinkInfo]._infos[LinkStrategy("static_pic")]
            for dep in ctx.attrs.cxx_deps
        ],
    )
    deps_link = deps_tset.project_as_args("default")
    # *BUCKAL-ONLY* On an MSVC target, leave CC/CXX/LD/AR unset and let the `cc`
    # crate find cl.exe on PATH itself. The `cc` crate decides whether it is
    # driving MSVC or gcc by looking at the *file name* of $CC, so handing it a
    # `__cc_shim.bat` makes it guess gcc and emit gcc-only flags
    # (`-ffunction-sections`, `-O0`, ...) that cl.exe rejects outright. The
    # shims' cross-compilation flags are gcc/clang spellings anyway, so there is
    # nothing for them to contribute here.
    #
    # compiler_type is one of: "clang", "gcc", "windows" (cl.exe), "clang_cl",
    # "windows_ml64", "nasm".
    if cxx_toolchain_info.c_compiler_info.compiler_type not in ("windows", "windows_ml64"):
        sanitizer_flags = ["-fno-sanitize=all"]
        ld_shim = _make_cc_shim(
            ctx = ctx,
            name = "__ld_shim",
            cmd = cmd_args(
                cxx_toolchain_info.linker_info.linker,
                cxx_toolchain_info.linker_info.linker_flags or [],
                rust_toolchain_info.linker_flags,
                sanitizer_flags,
            ),
        )
        # Keep C/C++ compiler link phases routed through the LD shim so non-default
        # linkers and linker flags stay consistent with env[LD] selection.
        #
        # *BUCKAL-ONLY* This is derived from the unwrapped `ld_shim` on purpose:
        # `parent = 1` needs to operate on the artifact path, not on a string
        # `_native_script_path` has already rewritten. It does not need the
        # rewrite either -- the compiler driver consumes it, and drivers accept
        # `/` on Windows. Only the values handed to build scripts do.
        compiler_linker = (
            cmd_args(ld_shim, parent = 1, format = "-B{}")
            if ctx.attrs._exec_os_type[OsLookup].script == ScriptLanguage("sh")
            else cmd_args(ld_shim, format = "--ld-path={}")
        )
        env["LD"] = _native_script_path(ctx, ld_shim)
        env["CC"] = _native_script_path(ctx, _make_cc_shim(
            ctx = ctx,
            name = "__cc_shim",
            cmd = cmd_args(
                cxx_toolchain_info.c_compiler_info.compiler,
                compiler_linker,
                cxx_toolchain_info.c_compiler_info.preprocessor_flags,
                cxx_toolchain_info.c_compiler_info.compiler_flags,
                deps_preprocessor_flags,
                deps_link,
                sanitizer_flags,
                ctx.attrs.cxx_flags,
                ["--target={}".format(target_triple)] if target_triple else [],
            ),
        ))
        env["CXX"] = _native_script_path(ctx, _make_cc_shim(
            ctx = ctx,
            name = "__cxx_shim",
            cmd = cmd_args(
                cxx_toolchain_info.cxx_compiler_info.compiler,
                compiler_linker,
                cxx_toolchain_info.cxx_compiler_info.preprocessor_flags,
                cxx_toolchain_info.cxx_compiler_info.compiler_flags,
                deps_preprocessor_flags,
                deps_link,
                sanitizer_flags,
                ctx.attrs.cxx_flags,
                ["--target={}".format(target_triple)] if target_triple else [],
            ),
        ))
        env["AR"] = _native_script_path(ctx, _make_cc_shim(
            ctx = ctx,
            name = "__ar_shim",
            cmd = cmd_args(cxx_toolchain_info.linker_info.archiver),
        ))

    # Environment variables specified in the target's attributes get priority
    # over all the above.
    for k, v in ctx.attrs.env.items():
        env[k] = cmd_args(v, relative_to = cwd)

    ctx.actions.run(
        cmd,
        env = env,
        category = "buildscript",
        # *BUCKAL-ONLY* Record the failed program in `--build-report`.
        error_handler = buildscript_error_handler,
    )

    # `out_dir` and `cwd` are both listed as `other_outputs` of the
    # `rustc_flags` sub-target, and that is load-bearing rather than tidy. A
    # build script that emits `cargo:rustc-link-search=native=<dir>/lib` makes
    # the runner write a `-Lnative=<dir>/lib` line into `rustc_flags`, which
    # `rustc_action.py` reads at action time. That is a plain string: buck2
    # sees no dependency edge from the consuming `rust_library` to the
    # directory it names, so a consumer build materializes `rustc_flags` and
    # leaves that directory on the floor whenever the buildscript action is
    # served from cache rather than executed here. The `-L` then names a
    # directory that does not exist and every link fails with the import
    # library missing (`LNK1181` on MSVC) while `check` stays green, because
    # `check` does not link. `other_outputs` is what re-attaches the edge:
    # `$(location :...[rustc_flags])` carries them as hidden inputs, so
    # anything that reads the flags file also forces the directories those
    # flags point into.
    #
    # Both directories have to be listed. A link search path can land under
    # `OUT_DIR` (the usual `cc`/`cmake` crate shape) or under the build
    # script's `cwd` (every `windows_*_msvc` crate does this), and the two are
    # separate declared outputs.
    return [DefaultInfo(
        default_output = None,
        sub_targets = {
            "cwd": [DefaultInfo(default_output = cwd)],
            "out_dir": [DefaultInfo(default_output = out_dir)],
            "rustc_flags": [DefaultInfo(
                default_output = rustc_flags,
                # Keep the generated native artifacts as hidden inputs when this
                # response file is consumed through $(location ...[rustc_flags]).
                other_outputs = [out_dir, cwd],
            )],
            # Metadata values commonly name files under this run's `OUT_DIR`
            # or `cwd` (a native dep's include dir), so carry both along for
            # the dependent runner the same way `rustc_flags` does.
            "metadata": [DefaultInfo(
                default_output = metadata,
                other_outputs = [out_dir, cwd],
            )],
        },
    )]

_cargo_buildscript_rule = rule(
    impl = _cargo_buildscript_impl,
    attrs = {
        "buildscript": attrs.exec_dep(providers = [RunInfo]),
        "cxx_deps": attrs.list(attrs.dep(), default = []),
        "cxx_flags": attrs.list(attrs.arg(), default = []),
        "env": attrs.dict(key = attrs.string(), value = attrs.arg(), default = {}),
        # *BUCKAL-ONLY* list of environment variable source files to set for the buildscript
        "env_srcs": attrs.list(attrs.dep(), default = []),
        "features": attrs.list(attrs.string(), default = []),
        "filegroup_for_manifest_dir": attrs.option(attrs.dict(key = attrs.string(), value = attrs.source()), default = None),
        "manifest_dir": attrs.option(attrs.dep(), default = None),
        # *BUCKAL-ONLY* `[buckal] num_jobs`, read by the `buildscript_run` macro:
        # buck2 does not allow reading the config during analysis.
        "num_jobs": attrs.option(attrs.string(), default = None),
        "package_name": attrs.string(),
        "runner": attrs.default_only(attrs.exec_dep(providers = [RunInfo], default = "buckal//tool:buildscript_run")),
        # *IMPORTANT* rustc_cfg must be a `dep` and not an `exec_dep` because
        # we want the `rustc --cfg` for the target platform, not the exec platform.
        "rustc_cfg": attrs.dep(default = "prelude//rust/tools:rustc_cfg"),
        "rustc_host_tuple": attrs.dep(default = "prelude//rust/tools:rustc_host_tuple"),
        "version": attrs.string(),
        "_cxx_toolchain": toolchains_common.cxx(),
        "_exec_os_type": buck.exec_os_type_arg(),
        "_rust_internal_tools_toolchain": attrs.default_only(
            attrs.toolchain_dep(default = "prelude//rust/tools:internal_tools_toolchain"),
        ),
        "_rust_toolchain": toolchains_common.rust(),
    },
    # Always empty, but needed to prevent errors
    uses_plugins = [RustProcMacroPlugin],
)

def buildscript_run(
        name,
        buildscript_rule,
        package_name,
        version,
        platform = {},
        # path to crate's directory in source tree, e.g. "vendor/serde-1.0.100"
        local_manifest_dir = None,
        # target or subtarget containing crate, e.g. ":serde.git[serde]"
        manifest_dir = None,
        buildscript_compatible_with = None,
        **kwargs):
    kwargs = apply_platform_attrs(platform, kwargs)

    if manifest_dir == None and local_manifest_dir == None:
        existing_filegroup_name = "{}-{}.crate".format(package_name, version)
        if rule_exists(existing_filegroup_name):
            manifest_dir = ":{}".format(existing_filegroup_name)
        else:
            local_manifest_dir = "vendor/{}-{}".format(package_name, version)

    filegroup_for_manifest_dir = None
    if local_manifest_dir != None:
        prefix_with_trailing_slash = "{}/".format(local_manifest_dir)
        filegroup_for_manifest_dir = {
            path.removeprefix(prefix_with_trailing_slash): path
            for path in glob(["{}/**".format(local_manifest_dir)])
        }

    def platform_buildscript_build_name(plat):
        if name.endswith("-build-script-run"):
            # This is the expected case for Reindeer-generated targets, which
            # come in pairs build-script-run and build-script-build.
            return "{}-build-script-build-{}".format(
                name.removesuffix("-build-script-run"),
                plat,
            )
        else:
            return "{}-{}".format(name, plat)

    for i, plat in enumerate(get_reindeer_platform_names()):
        transition_alias(
            name = platform_buildscript_build_name(plat),
            actual = buildscript_rule,
            incoming_transition = "prelude//rust/buildscript:buildscript_platform_transition[{}]".format(i),
            target_compatible_with = buildscript_compatible_with,
            visibility = [],
        )

    buildscript_rule = selects.apply(
        get_reindeer_platforms(),
        lambda plat: buildscript_rule if plat == None else ":{}".format(platform_buildscript_build_name(plat)),
    )

    _cargo_buildscript_rule(
        name = name,
        buildscript = buildscript_rule,
        package_name = package_name,
        version = version,
        filegroup_for_manifest_dir = filegroup_for_manifest_dir,
        manifest_dir = manifest_dir,
        num_jobs = read_config("buckal", "num_jobs"),
        **kwargs
    )

# Build scripts run `$RUSTC` through a shell on Windows, and a `.bat` reached
# via a `/`-separated path is rejected by cmd.exe. With the prelude emitting
# `/` separators on every exec platform (use_windows_path_separators = False),
# the rustc shim handed to build scripts must be re-spelled natively. The shim
# is exec-platform-local, so this leaks nothing into a digest another host
# could share.
#
# The CC/CXX/LD/AR shims need it too. `normalize_project_relative_tool_paths`
# in `buildscript_run.py` does spell most of them natively as a side effect of
# `os.path.abspath`, but it bails out early on an already-absolute value and on
# one whose file it cannot stat, and either case leaves `/` in a path that a
# build script then hands to cmd.exe. Since the prelude renders every path
# forward-slashed (`path_sep = "/"` in `rust/context.bzl`, unconditional as of
# the 2026-09-01 pin), that is reachable rather than theoretical.
def _native_script_path(ctx: AnalysisContext, path: cmd_args) -> cmd_args:
    if ctx.attrs._exec_os_type[OsLookup].os == Os("windows"):
        return cmd_args(path, replace_regex = ("/", "\\\\"))
    return path
