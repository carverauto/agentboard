defmodule Agentboard.OutboundWebhooks.KeyFile do
  @moduledoc """
  Reads one outbound signing key from a trusted mount root.

  The approved layout is a Kubernetes Secret volume: the configured file is a
  symlink into `..data`, which is itself a symlink to a timestamped directory.
  Every hop is resolved by hand and must stay inside the root's real path; the
  final target must be a regular file that is not group/world writable. Errors
  are a single opaque reason so paths and link targets never reach logs.
  """
  import Bitwise

  @max_hops 40
  @min_bytes 32
  @max_bytes 4096

  @spec read(String.t(), String.t()) :: {:ok, binary()} | {:error, :signing_unavailable}
  def read(path, root) when is_binary(path) and is_binary(root) do
    with false <- parent_component?(path),
         {:ok, root_real} <- realpath(Path.expand(root)),
         {:ok, components} <- relative(Path.expand(path), Path.expand(root)),
         {:ok, final} <- walk(root_real, components, root_real, 0),
         {:ok, %File.Stat{type: :regular, mode: mode, size: size}} <- File.lstat(final),
         true <- (mode &&& 0o022) == 0,
         true <- size > 0 and size <= @max_bytes + 1,
         {:ok, bytes} <- File.read(final),
         key = strip_newline(bytes),
         true <- byte_size(key) >= @min_bytes and byte_size(key) <= @max_bytes do
      {:ok, key}
    else
      _ -> {:error, :signing_unavailable}
    end
  end

  def read(_, _), do: {:error, :signing_unavailable}

  # Documented convention: exactly one trailing LF is ignored; nothing else is trimmed.
  defp strip_newline(bytes) do
    if String.ends_with?(bytes, "\n"),
      do: binary_part(bytes, 0, byte_size(bytes) - 1),
      else: bytes
  end

  defp relative(path, root) do
    cond do
      path == root -> {:error, :root}
      String.starts_with?(path, root <> "/") -> {:ok, Path.split(Path.relative_to(path, root))}
      true -> {:error, :outside}
    end
  end

  defp parent_component?(path), do: ".." in Path.split(path)

  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp walk(current, [], _root, _hops), do: {:ok, current}
  defp walk(current, ["." | rest], root, hops), do: walk(current, rest, root, hops)

  defp walk(current, [".." | rest], root, hops) do
    parent = Path.dirname(current)

    if current != root and inside?(parent, root),
      do: walk(parent, rest, root, hops),
      else: {:error, :escape}
  end

  defp walk(current, [component | rest], root, hops) do
    candidate = Path.join(current, component)

    case File.lstat(candidate) do
      {:ok, %File.Stat{type: :symlink}} when hops < @max_hops ->
        with {:ok, target} <- :file.read_link_all(String.to_charlist(candidate)) do
          target = List.to_string(target)

          if Path.type(target) == :absolute do
            expanded = Path.expand(target)

            if not parent_component?(target) and inside?(expanded, root) and expanded != root,
              do:
                walk(root, Path.split(Path.relative_to(expanded, root)) ++ rest, root, hops + 1),
              else: {:error, :escape}
          else
            walk(current, Path.split(target) ++ rest, root, hops + 1)
          end
        end

      {:ok, %File.Stat{type: :directory}} when rest != [] ->
        walk(candidate, rest, root, hops)

      {:ok, %File.Stat{type: :regular}} when rest == [] ->
        {:ok, candidate}

      _ ->
        {:error, :unusable}
    end
  end

  # The trusted root itself may be a symlink; resolve it without containment.
  defp realpath(path), do: resolve_all("/", tl(Path.split(path)), 0)

  defp resolve_all(current, [], _), do: {:ok, current}
  defp resolve_all(_current, _rest, hops) when hops > @max_hops, do: {:error, :loop}
  defp resolve_all(current, ["." | rest], hops), do: resolve_all(current, rest, hops)

  defp resolve_all(current, [".." | rest], hops),
    do: resolve_all(Path.dirname(current), rest, hops)

  defp resolve_all(current, [component | rest], hops) do
    candidate = Path.join(current, component)

    case File.lstat(candidate) do
      {:ok, %File.Stat{type: :symlink}} ->
        with {:ok, target} <- :file.read_link_all(String.to_charlist(candidate)) do
          target = List.to_string(target)

          if Path.type(target) == :absolute,
            do: resolve_all("/", tl(Path.split(target)) ++ rest, hops + 1),
            else: resolve_all(current, Path.split(target) ++ rest, hops + 1)
        end

      {:ok, %File.Stat{type: :directory}} ->
        resolve_all(candidate, rest, hops)

      _ ->
        {:error, :unusable}
    end
  end
end
