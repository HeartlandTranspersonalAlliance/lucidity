{
  writeShellApplication,
  bash,
  coreutils,
  jq,
  util-linux,
  git,
  gh,
  opentofu,
  awscli2,
  python3,
  diffutils,
  restic,
  systemd,
  findutils,
  gnugrep,
  gnused,
  nebula,
}:
writeShellApplication {
  name = "lucidity";
  runtimeInputs = [bash coreutils jq util-linux git gh opentofu awscli2 python3 diffutils restic systemd findutils gnugrep gnused nebula];
  text = builtins.replaceStrings ["@backup@"] ["${../../scripts/backup.sh}"] (builtins.readFile ../../scripts/lucidity.sh);
}
