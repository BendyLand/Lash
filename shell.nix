let
  nixpkgs = fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/2074cc672349f14240fb7ea90d509e0b643e9dd4.tar.gz";
    sha256 = "sha256-QG/HY0t5t3sfT2ozW/Ikis5Klqf0X4nfTuLvFaBpNno=";
  };
  pkgs = import nixpkgs {};
in
pkgs.mkShell {
  buildInputs = [
    pkgs.zig_0_17
    pkgs.zls_0_17
  ];

  shellHook = ''
    echo "--- lash development environment (Zig ${pkgs.zig_0_17.version}) ---"
  '';
}

