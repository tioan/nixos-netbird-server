# Every module of the flake. Each one does nothing until its enable option
# is set.
{
  imports = [
    ./combined.nix
    ./proxy.nix
    ./upload.nix
  ];
}
