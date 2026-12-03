{
  description = "Composable agent question CLI";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    # The canonical provider/v1 contract. schema/narrow.cue adds Ask's rules on
    # top of it; schema/provider.schema.json must stay byte-identical to its export.
    provider-spec = {
      url = "github:roshbhatia/provider-spec/v1.0.0";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      provider-spec,
      ...
    }:
    let
      supportedSystems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      eachSystem = nixpkgs.lib.genAttrs supportedSystems;
      providerDirectories = nixpkgs.lib.filterAttrs (
        name: type:
        type == "directory"
        && builtins.pathExists (./extras + "/${name}/default.nix")
        && builtins.pathExists (./extras + "/${name}/provider.yaml")
      ) (builtins.readDir ./extras);
      providerNames = builtins.attrNames providerDirectories;
    in
    {
      formatter = eachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        pkgs.writeShellApplication {
          name = "ask-format";
          runtimeInputs = [
            pkgs.fd
            pkgs.nixfmt
          ];
          text = ''
            if [ "$#" -gt 0 ] && [ "''${1#-}" = "$1" ]; then
              exec nixfmt "$@"
            fi
            exec fd --extension nix --type file --exec-batch nixfmt "$@"
          '';
        }
      );

      packages = eachSystem (
        system:
        let
          lib = nixpkgs.lib;
          pkgs = import nixpkgs {
            inherit system;
            config.allowUnfree = true;
          };
          version = "0.8.0";
          vendorHash = "sha256-4L/df1l1J7G8vZD8x85XM/uZGQ/tdidxI9ZptumoJxY=";
          buildGo =
            {
              name,
              subPackage,
              builtName ? builtins.baseNameOf subPackage,
              check ? false,
            }:
            pkgs.buildGoModule {
              pname = name;
              inherit version vendorHash;
              src = ./.;
              subPackages = [ subPackage ];
              ldflags = [ "-X main.version=${version}" ];
              nativeCheckInputs = lib.optionals check [
                pkgs.cue
                pkgs.ripgrep
                pkgs.python3
                pkgs.uv
              ];
              doCheck = check;
              checkPhase = lib.optionalString check ''
                runHook preCheck
                go test -race ./...
                PROVIDER_SPEC=${provider-spec} ${pkgs.bash}/bin/bash ./hack/generate.sh --check
                runHook postCheck
              '';
              postInstall = lib.optionalString (builtName != name) ''
                mv "$out/bin/${builtName}" "$out/bin/${name}"
              '';
              meta.mainProgram = name;
            };
          ask =
            (buildGo {
              name = "ask";
              subPackage = "./cmd/ask";
              builtName = "ask";
              check = true;
            }).overrideAttrs
              (old: {
                nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.installShellFiles ];
                postInstall = (old.postInstall or "") + ''
                  installShellCompletion \
                    --cmd ask \
                    --bash <("$out/bin/ask" completion bash) \
                    --fish <("$out/bin/ask" completion fish) \
                    --zsh <("$out/bin/ask" completion zsh)
                  mkdir -p "$out/share/nushell/vendor/autoload"
                  "$out/bin/ask" completion nu > "$out/share/nushell/vendor/autoload/ask.nu"
                  mkdir -p "$out/share/ask/schema"
                  cp schema/*.json "$out/share/ask/schema/"
                '';
              });
          mkProvider = import ./extras/package.nix {
            inherit lib pkgs version;
            buildGo = args: (buildGo args).overrideAttrs { inherit (ask) goModules; };
          };
          providerScope = pkgs // {
            inherit mkProvider;
          };
          allProviders = lib.genAttrs providerNames (
            name: lib.callPackageWith providerScope (./extras + "/${name}/default.nix") { }
          );
          providers = lib.filterAttrs (
            _: package: lib.meta.availableOn pkgs.stdenv.hostPlatform package
          ) allProviders;
          extras = pkgs.symlinkJoin {
            name = "ask-extras-${version}";
            paths = lib.attrValues providers;
            passthru.providers = providers;
          };
          full = pkgs.symlinkJoin {
            name = "ask-full-${version}";
            paths = [
              ask
              extras
            ];
          };
          providerOutputs = lib.mapAttrs' (
            name: package: lib.nameValuePair "provider-${name}" package
          ) providers;
        in
        {
          inherit ask extras full;
          default = ask;
        }
        // providerOutputs
      );

      apps = eachSystem (system: {
        default = {
          type = "app";
          program = "${nixpkgs.lib.getExe self.packages.${system}.default}";
        };
      });

      checks = eachSystem (
        system:
        let
          lib = nixpkgs.lib;
          pkgs = nixpkgs.legacyPackages.${system};
          packages = self.packages.${system};
          names = builtins.attrNames packages.extras.providers;
          providerCheck =
            name:
            let
              package = packages."provider-${name}";
            in
            pkgs.runCommand "ask-provider-${name}-validation"
              {
                nativeBuildInputs = [
                  pkgs.jq
                  pkgs.yq-go
                ];
              }
              ''
                export HOME="$TMPDIR/home"
                export XDG_CONFIG_HOME="$TMPDIR/config"
                export XDG_DATA_HOME="$TMPDIR/data"
                export XDG_DATA_DIRS="${package}/share"
                unset ASK_CONFIG ASK_PROVIDER ASK_PROVIDER_DEFAULT ASK_PROVIDERS_DIRECTORY
                export ASK_PROVIDER_PATH=""
                export PATH="${package}/bin:${packages.ask}/bin:${pkgs.jq}/bin:${pkgs.gnugrep}/bin:${pkgs.coreutils}/bin"
                mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME"

                test -x "${package}/bin/ask-provider-${name}"
                test -f "${package}/share/ask/providers/${name}/provider.yaml"
                ${
                  if package.providerRuntime == null then
                    ''
                      mapfile -t probeArgs < <(${lib.getExe pkgs.yq-go} -r '.actions["provider.validate"].argv[]' "${package}/share/ask/providers/${name}/provider.yaml")
                      printf '%s\n' '{"version":"provider/v1","action":"provider.validate","request":{}}' |
                        "${package}/bin/ask-provider-${name}" "''${probeArgs[@]}" |
                        jq -e '.version == "provider/v1" and .status == "ok"'
                    ''
                  else
                    ''
                      ask provider validate "${name}"
                    ''
                }
                test "$(ask provider list --json | jq 'length')" -eq 1
                ask provider list | grep -F "command: ask-provider-${name}"
                touch "$out"
              '';
          isolatedChecks = map providerCheck names;
        in
        {
          default = packages.ask;
          core-neutral =
            pkgs.runCommand "ask-provider-neutral-source"
              {
                nativeBuildInputs = [
                  pkgs.ripgrep
                  pkgs.python3
                  pkgs.uv
                ];
              }
              ''
                cd ${./.}
                ${pkgs.bash}/bin/bash ./hack/audit-provider-neutral.sh
                touch "$out"
              '';
          no-providers =
            pkgs.runCommand "ask-no-providers"
              {
                nativeBuildInputs = [
                  pkgs.findutils
                  pkgs.jq
                ];
              }
              ''
                    export HOME="$TMPDIR/home"
                export XDG_CONFIG_HOME="$TMPDIR/config"
                export XDG_DATA_HOME="$TMPDIR/data"
                export XDG_DATA_DIRS="$TMPDIR/system-data"
                unset ASK_CONFIG ASK_PROVIDER ASK_PROVIDER_DEFAULT ASK_PROVIDERS_DIRECTORY
                export ASK_PROVIDER_PATH=""
                    mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_DATA_DIRS"
                    test "$(${packages.ask}/bin/ask provider list --json | jq 'length')" -eq 0
                    test ! -e "${packages.ask}/share/ask/providers"
                    if ${pkgs.findutils}/bin/find "${packages.ask}/bin" -name 'ask-provider*' -print -quit | grep -q .; then
                      exit 1
                    fi
                    if ${packages.ask}/bin/ask -q "test prompt" >answer 2>error; then
                      exit 1
                    fi
                grep -F "say which agent to run" error
                    touch "$out"
              '';
          providers = pkgs.linkFarm "ask-provider-validations" (
            lib.imap0 (index: path: {
              name = builtins.elemAt names index;
              inherit path;
            }) isolatedChecks
          );
          full = pkgs.runCommand "ask-full-provider-layout" { nativeBuildInputs = [ pkgs.jq ]; } ''
            export HOME="$TMPDIR/home"
            export XDG_CONFIG_HOME="$TMPDIR/config"
            export XDG_DATA_HOME="$TMPDIR/data"
            export XDG_DATA_DIRS="${packages.full}/share"
            unset ASK_CONFIG ASK_PROVIDER ASK_PROVIDER_DEFAULT ASK_PROVIDERS_DIRECTORY
            export ASK_PROVIDER_PATH=""
            mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME"
            test "$(${packages.full}/bin/ask provider list --json | jq 'length')" -eq ${toString (builtins.length names)}
            touch "$out"
          '';
          provider-aggregate-boundary =
            pkgs.runCommand "ask-provider-aggregate-boundary" { nativeBuildInputs = [ pkgs.findutils ]; }
              ''
                ${lib.concatMapStringsSep "\n" (
                  name: ''test -x "${packages.extras}/bin/ask-provider-${name}"''
                ) names}
                touch "$out"
              '';
          # The committed schema is the pinned spec export, the manifests satisfy
          # the spec plus schema/narrow.cue, and the binary reports the spec
          # version the flake pins.
          provider-spec-contract =
            pkgs.runCommand "ask-provider-spec-contract"
              {
                nativeBuildInputs = [
                  pkgs.cue
                  pkgs.diffutils
                ];
              }
              ''
                cd ${./.}
                export HOME="$TMPDIR"
                diff -u ${provider-spec}/schema/provider.schema.json schema/provider.schema.json
                for manifest in extras/*/provider.yaml; do
                  cue vet -d '#Manifest' ${provider-spec}/provider.cue schema/narrow.cue "$manifest"
                done
                for fixture in schema/fixtures/*.yaml; do
                  if cue vet -d '#Manifest' ${provider-spec}/provider.cue schema/narrow.cue "$fixture" 2>/dev/null; then
                    echo "reject expected: $fixture" >&2
                    exit 1
                  fi
                done
                ${packages.ask}/bin/ask --version | grep --fixed-strings --line-regexp "provider/v1 spec $(cat ${provider-spec}/VERSION)"
                touch "$out"
              '';
          media-freshness =
            pkgs.runCommand "ask-media-freshness"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.findutils
                ];
              }
              ''
                cp -R ${./.} source
                chmod -R u+w source
                cd source
                bash ./hack/screenshots.sh --check
                touch "$out"
              '';
        }
      );

      devShells = eachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShellNoCC {
            packages = [
              pkgs.python3
              pkgs.uv
              pkgs.ffmpeg
              pkgs.git
              pkgs.go
              pkgs.gopls
              pkgs.gotools
              pkgs.go-tools
              pkgs.goreleaser
              pkgs.cue
              pkgs.coreutils
              pkgs.findutils
              pkgs.ripgrep
              pkgs.charm-freeze
              pkgs.vhs
              pkgs.fish
              pkgs.nushell
              pkgs.shfmt
              pkgs.shellcheck
            ];
            shellHook = ''
              export GOTOOLCHAIN=local
              export PROVIDER_SPEC=${provider-spec}
            '';
          };
        }
      );
    };
}
