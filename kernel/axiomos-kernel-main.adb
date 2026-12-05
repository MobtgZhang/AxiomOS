with AxiomOS.Architecture;
with AxiomOS.Boot.Protocol;
with AxiomOS.HAL.Console;
with AxiomOS.HAL.CPU;
with AxiomOS.HAL.SMP;
with AxiomOS.HAL.Clock;
with AxiomOS.HAL.MMU;
with AxiomOS.Kernel.State;
with AxiomOS.Kernel.Selftest;
with AxiomOS.Kernel.Users;
with AxiomOS.Kernel.Devices;
with AxiomOS.Kernel.Storage_Console;
with AxiomOS.Memory.Bootstrap;
with AxiomOS.VFS.Tmpfs;
with AxiomOS.VFS.Ustar;
with AxiomOS.Raw;
with AxiomOS.Drivers.Virtio_Block;
with AxiomOS.VFS.Mounts;
with AxiomOS.Storage;
package body AxiomOS.Kernel.Main is
   use type U32, U64, Storage.Format;
   procedure Entry_Point (Info_Address : U64) is
      Info : Boot.Protocol.Boot_Info
        with Import, Address => Raw.Address (Info_Address);
      S : Status;
      Data_Write : constant Boolean := (Info.Flags and Boot.Protocol.Allow_EXT_Data_Write) /= 0;
      procedure Ready is
      begin
         HAL.Console.Line ("AXIOM:KERNEL:READY");
         if Data_Write then Storage_Console.Run; end if;
      end Ready;
   begin
      HAL.CPU.Disable_Interrupts;
      HAL.Console.Line ("AXIOM:KERNEL:ENTER " & Architecture.Name);
      if not Boot.Protocol.Valid (Info) then HAL.Console.Panic ("Boot_Info ABI"); end if;
      HAL.Clock.Initialize (Info, S);
      if S /= Success then HAL.Console.Panic ("monotonic clock"); end if;
      HAL.Console.Line ("AXIOM:CLOCK:PASS");
      State.Initialize;
      Memory.Bootstrap.Import_Map (Info, HAL.MMU.Kernel_Identity_Limit, State.Pages, S);
      if S /= Success then HAL.Console.Panic ("physical memory map"); end if;
      HAL.Console.Put ("AxiomOS usable pages: ");
      HAL.Console.Hex (U64 (State.Pages.Available));
      HAL.Console.Line ("");
      VFS.Tmpfs.Initialize (State.Files);
      if Info.Initramfs_Size = 0 or else Info.Initramfs_Size > 8 * 1024 * 1024
      then HAL.Console.Panic ("initramfs size"); end if;
      declare
         Archive : Bytes (0 .. Natural (Info.Initramfs_Size) - 1)
           with Import, Address => Raw.Address (Info.Initramfs_Base);
      begin
         VFS.Ustar.Mount_Ustar (State.Files, Archive, S);
      end;
      if S /= Success then HAL.Console.Panic ("initramfs corrupt"); end if;
      Selftest.Run (Info);
      Devices.Initialize (Info, S);
      if S /= Success then HAL.Console.Panic ("block device lifecycle"); end if;
      VFS.Mounts.Mount_Root (State.Files,
        (Read => Drivers.Virtio_Block.Read'Access, Base => 0,
         Length => Drivers.Virtio_Block.Capacity,
         Write => (if Drivers.Virtio_Block.Writable then Drivers.Virtio_Block.Write'Access else null),
         Flush => (if Drivers.Virtio_Block.Writable then Drivers.Virtio_Block.Flush'Access else null)), S,
         Allow_Data_Write => Data_Write);
      if S /= Success or else
        (if Data_Write then not State.Files.Root_Volume.Data_Write
         else State.Files.Root_Volume.Kind /= Storage.EXT4) then
         HAL.Console.Put ("mount status="); HAL.Console.Hex (U64 (Status'Pos (S)));
         HAL.Console.Panic ("root mount");
      end if;
      if State.Files.Root_Volume.Kind = Storage.EXT4 then
         HAL.Console.Line ("AXIOM:ROOT:EXT4:PASS");
      end if;
      if State.Files.Root_Volume.Journal_Replayed then HAL.Console.Line ("AXIOM:EXT:REPLAY:PASS"); end if;
      VFS.Mounts.Mount_Tmpfs (State.Files, "/tmp", S);
      if S /= Success then HAL.Console.Panic ("tmpfs mount"); end if;
      HAL.SMP.Initialize (Info, State.Pages, State.CPUs, S);
      if S = Unsupported then
         HAL.Console.Line ("AXIOM:SMP:HARDWARE:UNSUPPORTED");
      elsif S /= Success then HAL.Console.Panic ("SMP startup");
      end if;
      Devices.Check_Concurrent (S);
      if S /= Success then HAL.Console.Panic ("concurrent block I/O"); end if;
      Users.Run (Info, S);
      if S = Unsupported then
         HAL.Console.Line ("AXIOM:USER:HARDWARE:UNSUPPORTED");
         Ready;
         HAL.CPU.Halt;
      elsif S /= Success then
         HAL.Console.Put ("user status="); HAL.Console.Hex (U64 (Status'Pos (S)));
         HAL.Console.Panic ("user runtime");
      end if;
      Users.Serve (Ready'Access);
   end Entry_Point;
end AxiomOS.Kernel.Main;
