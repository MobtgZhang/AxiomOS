with AxiomOS.Kernel.State;
with AxiomOS.Drivers.Registry;
with AxiomOS.Drivers.Lifecycle;
with AxiomOS.Drivers.PCI;
with AxiomOS.Drivers.Virtio_Block;
with AxiomOS.Drivers.Virtio_Entropy;
with AxiomOS.HAL.Console;
with AxiomOS.HAL.CPU;
with AxiomOS.HAL.Interrupts;
with AxiomOS.SMP.Work;
package body AxiomOS.Kernel.Devices is
   use type U64;
   package Block renames Drivers.Virtio_Block;
   package Entropy renames Drivers.Virtio_Entropy;
   Virtio_Vendor : constant U16 := 16#1AF4#;
   Virtio_Block_Product : constant U16 := 16#1042#;
   Virtio_Entropy_Product : constant U16 := 16#1044#;
   Expected : Bytes (0 .. 511);
   Entropy_Id : Natural;
   procedure Start_Block (Description : Drivers.Device; Result : out Status) is
   begin
      Block.Initialize (Description.PCI_Config, State.Pages, Result);
   end Start_Block;
   procedure Stop_Block (Description : Drivers.Device; Result : out Status) is
      pragma Unreferenced (Description);
   begin Drivers.Virtio_Block.Shutdown (State.Pages, Result); end Stop_Block;
   procedure Start_Entropy (Description : Drivers.Device; Result : out Status) is
   begin Entropy.Start (Description.PCI_Config, State.Pages, Result); end Start_Entropy;
   procedure Stop_Entropy (Description : Drivers.Device; Result : out Status) is
      pragma Unreferenced (Description);
   begin Entropy.Stop (State.Pages, Result); end Stop_Entropy;

   procedure Check_Entropy (Device_Id : Positive; Result : out Status) is
      Before : constant Natural := State.Pages.Available;
      Count : Natural := 0;
      Data : Entropy.Sample;
      Read_Result : Status;
   begin
      for Run in 1 .. 2 loop
         Drivers.Lifecycle.Set_Running (State.Devices, Device_Id, Result);
         if Result /= Success then return; end if;
         for Request in 1 .. 9 loop
            Entropy.Read (Data, Count, Read_Result);
            exit when Read_Result /= Success;
         end loop;
         Drivers.Lifecycle.Stop (State.Devices, Device_Id, Result);
         if Result /= Success then return; end if;
         if Read_Result /= Success then Result := Read_Result; return; end if;
         if State.Pages.Available /= Before or else Count = 0 then Result := Corrupt; return; end if;
      end loop;
      HAL.Console.Line ("AXIOM:PCI:ENTROPY-DMA:PASS");
   end Check_Entropy;

   function Entropy_Config_Address return U64 is
     (if Entropy_Id = 0 then 0 else State.Devices.Devices (Entropy_Id).PCI_Config);

   procedure Check_Entropy_Interrupts (Result : out Status) is
      Before : constant Natural := State.Pages.Available;
      Data : Entropy.Sample;
      Count : Natural;
      Read_Result : Status;
   begin
      Result := Success;
      if Entropy_Id = 0 then return; end if;
      if HAL.Interrupts.Block_Supported then
         Entropy.Enable_Interrupts (State.CPUs.CPUs (State.CPUs.Bootstrap).Hardware_Id, Result);
         if Result /= Success then return; end if;
         for Request in 1 .. 9 loop
            Entropy.Read (Data, Count, Result);
            exit when Result /= Success;
            if Count = 0 then Result := Corrupt; exit; end if;
         end loop;
      end if;
      Read_Result := Result;
      Drivers.Lifecycle.Stop (State.Devices, Entropy_Id, Result);
      if Result /= Success then return; end if;
      if State.Pages.Available /= Before + 1 then Result := Corrupt; return; end if;
      Drivers.Lifecycle.Remove (State.Devices, Entropy_Id, Result);
      if Result /= Success then return; end if;
      Entropy_Id := 0;
      Result := Read_Result;
      if Result = Success and then HAL.Interrupts.Block_Supported then
         HAL.Console.Line ("AXIOM:PCI:ENTROPY-IRQ:PASS");
      end if;
   end Check_Entropy_Interrupts;

   procedure Initialize (Info : Boot.Protocol.Boot_Info; Result : out Status) is
      Device_Id : Natural := 0;
      Block_Driver, Entropy_Driver, Before : Natural;
      Data : Bytes (0 .. 511);

      procedure Discover (Config : U64; Vendor, Product : U16; Result : out Status) is
         Id : Natural;
      begin
         Drivers.Registry.Match_PCI (State.Devices, Config, Vendor, Product, Id, Result);
         if Result = Not_Found then Result := Success; return; end if;
         if Result /= Success then return; end if;
         if State.Devices.Devices (Id).Driver = Block_Driver and then Device_Id = 0 then Device_Id := Id;
         elsif State.Devices.Devices (Id).Driver = Entropy_Driver and then Entropy_Id = 0 then Entropy_Id := Id; end if;
      end Discover;
      procedure Enumerate is new Drivers.PCI.Enumerate (Discover);
   begin
      Before := State.Pages.Available;
      Drivers.Registry.Register_Driver (State.Devices, Drivers.Block_Device, Virtio_Vendor, Virtio_Block_Product,
        Block_Driver, Result, Start_Block'Access, Stop_Block'Access);
      if Result /= Success then return; end if;
      Drivers.Registry.Register_Driver (State.Devices, Drivers.Entropy, Virtio_Vendor, Virtio_Entropy_Product,
        Entropy_Driver, Result, Start_Entropy'Access, Stop_Entropy'Access);
      if Result /= Success then return; end if;
      Enumerate (Info, Result);
      if Result /= Success then return; end if;
      if Device_Id = 0 then Result := Not_Found; return; end if;
      if State.Pages.Available /= Before or else Block.Capacity /= 0 then Result := Corrupt; return; end if;
      Drivers.Lifecycle.Set_Running (State.Devices, Device_Id, Result);
      if Result /= Success then return; end if;
      Drivers.Virtio_Block.Read (1024, Expected, Result);
      if Result /= Success then return; end if;
      Drivers.Lifecycle.Remove (State.Devices, Device_Id, Result);
      if Result /= Busy then Result := Corrupt; return; end if;
      Drivers.Lifecycle.Stop (State.Devices, Device_Id, Result);
      if Result /= Success then return; end if;
      if State.Pages.Available /= Before then Result := Corrupt; return; end if;
      Drivers.Virtio_Block.Read (1024, Data, Result);
      if Result /= IO_Error then Result := Corrupt; return; end if;
      Drivers.Lifecycle.Set_Running (State.Devices, Device_Id, Result);
      if Result /= Success then return; end if;
      Drivers.Virtio_Block.Read (1024, Data, Result);
      if Result /= Success then return; end if;
      if Data /= Expected then Result := Corrupt; return; end if;
      HAL.Console.Line ("AXIOM:PCI:BIND:PASS");
      HAL.Console.Line ("AXIOM:BLOCK:RESET:PASS");
      HAL.Console.Line ("AXIOM:BLOCK:HARDWARE:PASS");
      if Entropy_Id /= 0 then
         Check_Entropy (Entropy_Id, Result);
         if Result /= Success then return; end if;
      end if;
   end Initialize;

   procedure Prepare_Entropy (Result : out Status) is
   begin
      Result := Success;
      if Entropy_Id /= 0 then Drivers.Lifecycle.Set_Running (State.Devices, Entropy_Id, Result); end if;
   end Prepare_Entropy;
   procedure Read_Work (CPU : SMP.CPU_Index; Argument : U64; Result : out Status) is
      pragma Unreferenced (CPU, Argument);
      Data : Bytes (0 .. 511);
   begin
      for I in 1 .. 8 loop
         Drivers.Virtio_Block.Read (1024, Data, Result);
         if Result /= Success then return; end if;
         if Data /= Expected then Result := Corrupt; return; end if;
      end loop;
   end Read_Work;
   procedure Check_Concurrent (Result : out Status) is
      Jobs : array (SMP.CPU_Index) of SMP.Work.Ticket;
   begin
      Block.Read (1024, Expected, Result);
      if Result /= Success then return; end if;
      for I in 1 .. State.CPUs.Count - 1 loop
         SMP.Work.Submit (I, Read_Work'Access, 0, Jobs (I), Result);
         if Result /= Success then return; end if;
      end loop;
      Read_Work (State.CPUs.Bootstrap, 0, Result);
      if Result /= Success then return; end if;
      for I in 1 .. State.CPUs.Count - 1 loop
         SMP.Work.Wait (Jobs (I), 10_000_000, Result);
         if Result /= Success then return; end if;
      end loop;
      HAL.Console.Line ("AXIOM:BLOCK:SMP:PASS");
   end Check_Concurrent;

   procedure Check_Interrupt_Read (Result : out Status) is
      use type U32;
      Ticket, Other, Rejected : Block.Request_Ticket;
      Data, Next_Sector : Block.Sector;
      Multi, Baseline : Bytes (0 .. Block.Max_Request_Bytes - 1);
      Before_Multi : U32;
   begin
      Block.Read (1536, Next_Sector, Result);
      if Result /= Success then return; end if;
      declare
         Before_Queue : constant U32 := Block.Interrupt_Completions;
      begin
         Block.Start_Read (2, Ticket, Result);
         if Result /= Success then return; end if;
         Block.Start_Read (3, Other, Result);
         if Result /= Success then return; end if;
         Block.Start_Read (4, Rejected, Result);
         if Result /= Busy then Result := Corrupt; return; end if;
         Block.Start_Flush (Rejected, Result);
         if Result /= Busy then Result := Corrupt; return; end if;
         Block.Collect (Rejected, Data, Result);
         if Result /= Bad_Handle then Result := Corrupt; return; end if;
         loop
            Block.Collect (Other, Data, Result);
            exit when Result /= Would_Block;
            HAL.CPU.Pause;
         end loop;
         if Result /= Success then return; end if;
         if Data /= Next_Sector then Result := Corrupt; return; end if;
         loop
            Block.Collect (Ticket, Data, Result);
            exit when Result /= Would_Block;
            HAL.CPU.Pause;
         end loop;
         if Result /= Success then return; end if;
         if Data /= Expected or else Block.Interrupt_Completions /= Before_Queue + 2 then
            Result := Corrupt; return;
         end if;
      end;
      if Block.Writable then
         Block.Start_Flush (Ticket, Result);
         if Result /= Success then return; end if;
         Block.Start_Read (2, Rejected, Result);
         if Result /= Busy then Result := Corrupt; return; end if;
         loop
            Block.Collect (Ticket, Data, Result);
            exit when Result /= Would_Block;
            HAL.CPU.Pause;
         end loop;
         if Result /= Success then return; end if;
      end if;
      HAL.Console.Line ("AXIOM:BLOCK:IRQ-QUEUE:PASS");
      Before_Multi := Block.Interrupt_Completions;
      Block.Start_Read (2, Ticket, Result);
      if Result /= Success then return; end if;
      Block.Read (1024, Data, Result);
      if Result /= Busy then Result := Corrupt; return; end if;
      Block.Shutdown (State.Pages, Result);
      if Result /= Busy then Result := Corrupt; return; end if;
      loop
         Block.Collect (Ticket, Data, Result);
         exit when Result /= Would_Block;
         HAL.CPU.Pause;
      end loop;
      if Result /= Success then return; end if;
      if Data /= Expected or else Block.Interrupt_Completions /= Before_Multi + 1 then
         Result := Corrupt;
         return;
      end if;
      Block.Collect (Ticket, Data, Result);
      if Result /= Bad_Handle then Result := Corrupt; return; end if;
      HAL.Console.Line ("AXIOM:BLOCK:ASYNC:PASS");
      Block.Read (1024, Baseline, Result);
      if Result /= Success then return; end if;
      Block.Start_Read (2, Other, Result, Length => Block.Sector_Size + 1);
      if Result /= Invalid_Argument then Result := Corrupt; return; end if;
      Block.Start_Read (Block.Capacity / Block.Sector_Size - 1, Other, Result, Length => Multi'Length);
      if Result /= Invalid_Argument then Result := Corrupt; return; end if;
      Before_Multi := Block.Interrupt_Completions;
      Block.Start_Read (2, Ticket, Result, Length => Multi'Length);
      if Result /= Success then return; end if;
      Block.Collect (Ticket, Data, Result);
      if Result /= Invalid_Argument then Result := Corrupt; return; end if;
      loop
         Block.Collect (Ticket, Multi, Result);
         exit when Result /= Would_Block;
         HAL.CPU.Pause;
      end loop;
      if Result /= Success then return; end if;
      if Multi /= Baseline or else Block.Interrupt_Completions /= Before_Multi + 1 then
         Result := Corrupt;
         return;
      end if;
      HAL.Console.Line ("AXIOM:BLOCK:IRQ-MULTISECTOR:PASS");
   end Check_Interrupt_Read;
end AxiomOS.Kernel.Devices;
