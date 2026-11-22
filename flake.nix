{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };
  outputs = {
    nixpkgs,
    flake-utils,
    ...
  }:
    flake-utils.lib.eachDefaultSystem (
      system: let
        pkgs = nixpkgs.legacyPackages.${system};
        llvm = pkgs.llvmPackages_20;
        pleaseKeepMyInputs = pkgs.writeTextDir "bin/.inputs" (builtins.concatStringsSep " " (builtins.attrValues {inherit nixpkgs;}));
      in {
        devShell = pkgs.mkShell {
          nativeBuildInputs = with pkgs;
            [
              vulkan-headers
              vulkan-loader
              vulkan-memory-allocator
              vulkan-utility-libraries
              vulkan-validation-layers

              pkg-config
              cmake
              gdb
              renderdoc
              valgrind
              shader-slang
              shaderc

              libX11.dev
              libXrandr.dev
              libXcursor.dev
              libXinerama.dev
              libXi.dev
              libXext.dev
              wayland
              wayland-scanner
              libdecor
              gtk3

              libxkbcommon

              pleaseKeepMyInputs
            ];
          shellHook = ''
            export CC=clang
            export CXX=clang++
            export VK_HEADERS_XML="${pkgs.vulkan-headers}/share/vulkan/registry/vk.xml"

            export LD_LIBRARY_PATH="${pkgs.lib.makeLibraryPath [pkgs.vulkan-loader pkgs.libX11 pkgs.libXrandr pkgs.libXcursor pkgs.libXinerama pkgs.libXi pkgs.libXext pkgs.wayland pkgs.libxkbcommon pkgs.libdecor]}"
          '';
        };
      }
    );
}
