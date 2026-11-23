defmodule Sfumato.TUI.WinConsole do
  @moduledoc """
  Correctif clavier pour la console Windows.

  Quand la console a le flag `ENABLE_VIRTUAL_TERMINAL_INPUT` (posé par le
  lecteur tty d'OTP 26+, par Git Bash/MSYS ou par le terminal hôte), Windows
  ne livre plus de vraies touches mais des séquences VT brutes, découpées
  caractère par caractère : crossterm (dans le NIF d'ExRatatui) voit alors
  Backspace comme `"\\d"` et ↑ comme `"["` + `"A"`.

  `disable_vt_input/0` retire ce flag sur `CONIN$` via un PowerShell enfant,
  qui partage la console de la BEAM. Sans effet hors de Windows.
  """

  @vt_input 0x0200

  # Retire ENABLE_VIRTUAL_TERMINAL_INPUT de CONIN$ et affiche "ancien nouveau".
  @script """
  $ErrorActionPreference = 'Stop'
  $ProgressPreference = 'SilentlyContinue'
  Add-Type -Namespace SfumatoWin -Name Console -MemberDefinition @'
  [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  public static extern IntPtr CreateFileW(string n, int a, int s, IntPtr p, int c, int f, IntPtr t);
  [DllImport("kernel32.dll", SetLastError=true)]
  public static extern bool GetConsoleMode(IntPtr h, out uint m);
  [DllImport("kernel32.dll", SetLastError=true)]
  public static extern bool SetConsoleMode(IntPtr h, uint m);
  '@
  $h = [SfumatoWin.Console]::CreateFileW('CONIN$', -1073741824, 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
  $m = [uint32]0
  if (-not [SfumatoWin.Console]::GetConsoleMode($h, [ref]$m)) { throw 'GetConsoleMode' }
  $n = $m -band (-bnot [uint32]#{@vt_input})
  if ($n -ne $m) { if (-not [SfumatoWin.Console]::SetConsoleMode($h, $n)) { throw 'SetConsoleMode' } }
  [Console]::Out.Write("$m $n")
  """

  @doc "Retire le mode VT input de la console. Renvoie `{:ok, {ancien, nouveau}}`."
  @spec disable_vt_input() ::
          {:ok, {non_neg_integer(), non_neg_integer()}} | {:error, term()} | :noop
  def disable_vt_input do
    if match?({:win32, _}, :os.type()), do: run(), else: :noop
  end

  defp run do
    encoded =
      @script |> :unicode.characters_to_binary(:utf8, {:utf16, :little}) |> Base.encode64()

    args = [
      "-NoProfile",
      "-NonInteractive",
      "-ExecutionPolicy",
      "Bypass",
      "-EncodedCommand",
      encoded
    ]

    # stderr redirigé : rien ne doit s'écrire par-dessus le TUI.
    case System.cmd("powershell", args, stderr_to_stdout: true) do
      {out, 0} ->
        case Regex.run(~r/(\d+) (\d+)\s*$/, out) do
          [_, old, new] -> {:ok, {String.to_integer(old), String.to_integer(new)}}
          nil -> {:error, {:unexpected_output, out}}
        end

      {out, status} ->
        {:error, {status, out}}
    end
  rescue
    e -> {:error, e}
  end
end
