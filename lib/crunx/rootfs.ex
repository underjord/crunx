defmodule Crunx.Rootfs do
  @moduledoc """
  Behaviour for things that provide a container's root filesystem.

  Crunx itself doesn't pull images or stack layers. It needs a directory.
  This behaviour is where image handling plugs in: an implementation can
  unpack an image, mount an overlay over cached layers or attach a block
  device in `c:prepare/2`, and undo it in `c:release/2`.

  A provider is given to `Crunx.Container` as `rootfs: {module, arg}`:

      Crunx.Container.start_link(
        spec: spec,
        rootfs: {MyApp.OverlayRootfs, image: "alpine:3.22", writable: true}
      )

  A plain path is shorthand for `{Crunx.Rootfs.Directory, path}`.

  ## Example

      defmodule MyApp.OverlayRootfs do
        @behaviour Crunx.Rootfs

        @impl true
        def prepare(id, opts) do
          layers = MyApp.Images.layers!(opts[:image])
          dir = Path.join("/run/myapp/rootfs", id)
          :ok = MyApp.Overlay.mount(layers, dir)
          {:ok, dir, dir}
        end

        @impl true
        def release(_id, dir), do: MyApp.Overlay.unmount(dir)
      end
  """

  @doc """
  Make the root filesystem for container `id` available.

  Returns the absolute path of the directory and a state term that is
  handed back to `c:release/2`.
  """
  @callback prepare(id :: String.t(), arg :: term()) ::
              {:ok, path :: Path.t(), state :: term()} | {:error, term()}

  @doc """
  Called after the container is gone, including when it failed to start.
  """
  @callback release(id :: String.t(), state :: term()) :: any()
end

defmodule Crunx.Rootfs.Directory do
  @moduledoc """
  The trivial `Crunx.Rootfs`: a directory that already exists.

      rootfs: {Crunx.Rootfs.Directory, "/data/rootfs/alpine"}
      rootfs: "/data/rootfs/alpine"
  """
  @behaviour Crunx.Rootfs

  @impl Crunx.Rootfs
  def prepare(_id, path) when is_binary(path) do
    path = Path.expand(path)
    if File.dir?(path), do: {:ok, path, nil}, else: {:error, {:rootfs_not_found, path}}
  end

  @impl Crunx.Rootfs
  def release(_id, _state), do: :ok
end
