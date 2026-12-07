{
  description = "CertiCoq-Wasm testing environment";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/master";
    flake-utils.url = "github:numtide/flake-utils";

    # The CertiRocq revision under test. A flake input rather than a
    # fetchFromGitHub, so selecting a revision needs no source hash:
    #   nix build .#wasm-benchmarks \
    #     --override-input certirocq-src github:CertiRocq/certirocq/<sha>
    # The lock records rev + narHash, and cross-owner overrides work, so
    # upstream-vs-fork comparisons need no extra machinery.
    certirocq-src = {
      url = "github:CertiRocq/certirocq/3cd85d214a715205dd7c61824f63448b774fa5bd";
      flake = false;
    };
  };
  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      certirocq-src,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        lib = nixpkgs.lib;
        pkgs = import nixpkgs {
          inherit system;
          config.allowUnfreePredicate =
            pkg:
            builtins.elem (lib.getName pkg) [
              "compcert"
            ];
        };

        # the CertiRocq revision under test, see the certirocq-src input
        certirocqRev = certirocq-src.rev;

        # MetaRocq snapshot, which has to move with the certirocq-src revision --
        # upstream tracks the *branch* `9.1` (.nix/config.nix, build.yml), so there is
        # no pin to copy and each era needs its own. Two boundaries found so far:
        #
        #   b700cc6a (2026-06-09, "Complete the MetaRocq pipeline") starts importing
        #     EImplementLazyForce, which the 1.5.1 release nixpkgs selects for Rocq 9.1
        #     does not have.  Revisions before it, including the 0.9.1 release, build
        #     against plain 1.5.1-9.1.  (ab814928 only pinned the snapshot in CI four
        #     months later; it is not the boundary.)
        #   1afbc3a4 (2026-10-31, "Update to latest MetaRocq 9.1 branch") needs
        #     165c28dd or later: plugins/plugin/plugin-manifest now lists the universe
        #     loop-checking modules (UnivLoopChecking, HornClauses, PartialLoopChecking,
        #     ...) that 8a431a84 introduced, and plugins/manifests/generate.py fails the
        #     build on a manifest that does not match the extracted ML.  This is late in
        #     the build, after all of theories/ compiles, so it looks like a packaging
        #     error rather than a version mismatch.
        #
        # c8cd4605 is the snapshot for the era in between (it was the branch tip for the
        # whole 2026-08-10..2026-10-30 gap). Current upstream uses Dune packages,
        # built with its bundled MetaRocq overlay and the 9.1 snapshot below.
        metarocqVersion = "1.5.1-9.1-12e029c8";
        metarocqRev = "12e029c84d1113dc432f6865c6ae605237186fd8";
        metarocqHash = "sha256-gCjt6LKRs52gdApXZc9QIyZezv2JtYZTZfWfNat+yJM=";

        rocqPackages = pkgs.rocqPackages_9_1.overrideScope (
          self: super: {
            # Match upstream's CompCert version; 3.18 breaks eval_load's proof.
            compcert = super.compcert.override { version = "3.17"; };
            # all metarocq-* attributes are derived from this one, so overriding the
            # release table here covers the erasure and safechecker plugins too
            metarocq = self.callPackage (certirocq-src + "/.nix/coq-overlays/metarocq") {
              mkCoqDerivation =
                drv:
                (self.mkCoqDerivation drv).override {
                  defaultVersion = metarocqVersion;
                  release.${metarocqVersion} = {
                    rev = metarocqRev;
                    hash = metarocqHash;
                  };
                };
            };

            # nixpkgs pairs Rocq 9.1 with wasmcert 2.2.0, which is what the CertiRocq
            # 0.9.1 release needs. Revisions after CertiRocq PR #166 (478e9a82) need
            # 2.2.1, e.g. for write_bytes_gen_preserve_length. Move this along with the
            # CertiRocq pin below.
            wasmcert = super.wasmcert.override { version = "2.2.1"; };

            # Use the build recipe shipped with the revision under test.
            CertiRocq = self.callPackage (certirocq-src + "/.nix/coq-overlays/CertiRocq") {
              version = toString certirocq-src;
            };
          }
        );
        rocq-core = rocqPackages.rocq-core;
        certirocq = rocqPackages.CertiRocq;

        # Both running and AOT-compiling the modules go through the Python
        # bindings (Module.serialize / Module.deserialize_file), so the wasmtime
        # CLI is no longer needed -- which also retires the version-matching
        # dance the two used to require.
        python3 = pkgs.python3.withPackages (ps: [
          ps.wasmtime
          ps.click
          ps.tqdm
        ]);

        wasm-benchmarks = pkgs.stdenv.mkDerivation {
          pname = "certirocq-wasm-benchmarks";
          version = builtins.substring 0 8 certirocqRev;
          inherit (certirocq) src;

          nativeBuildInputs = [
            rocq-core
            certirocq
          ];

          dontConfigure = true;
          enableParallelBuilding = true;

          # Only revisions after upstream renamed benchmarks/ -> tests/ (a3f40fd7)
          # are supported. Earlier ones, including the 0.9.1 release, compile under
          # the logical path CertiRocq.Benchmarks and so emit
          # CertiRocq.Benchmarks.wasm.tests.*.wasm, which none of the evaluation
          # scripts read -- they all hardcode CertiRocq.Tests, as do the staged
          # evaluation/binaries/* folders.
          buildPhase = ''
            runHook preBuild

            if [ ! -d tests ]; then
              echo "No tests/ directory: this revision predates the" >&2
              echo "benchmarks/ -> tests/ rename (a3f40fd7) and is not supported." >&2
              exit 1
            fi

            # Compile the benchmark library directly; upstream now uses Dune
            # and no longer ships tests/lib/_CoqProject.
            for module in Binom Color vs sha256 coind stack_machine; do
              rocq c -R tests CertiRocq.Tests tests/lib/$module.v
            done

            # some benchmarks (e.g. vs_hard) need a lot of stack to compile
            ulimit -s unlimited || true
            (cd tests/wasm && rocq c -R .. CertiRocq.Tests tests.v)

            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall

            mkdir -p $out
            cp tests/wasm/CertiRocq.Tests.wasm.tests.*.wasm $out/
            test "$(ls $out/*.wasm | wc -l)" = "$(grep -c . tests/wasm/TESTS)"

            runHook postInstall
          '';
        };

      in
      {
        packages.default = certirocq;
        packages.wasm-benchmarks = wasm-benchmarks;

        devShells.default = pkgs.mkShell {
          name = "shell";
          packages = [
            certirocq
            rocq-core
            rocqPackages.read-file
            rocqPackages.wasmcert
            pkgs.wasm-tools
            pkgs.binaryen
            pkgs.nodejs_24
            pkgs.wasmtime
            python3
            rocqPackages.vsrocq-language-server
          ];
          shellHook = ''
            echo "Entered nix shell."
          '';
        };
      }
    );
}
