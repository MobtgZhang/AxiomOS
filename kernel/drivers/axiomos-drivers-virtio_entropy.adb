with AxiomOS.Drivers.DMA;
with AxiomOS.Drivers.PCI;
with AxiomOS.Drivers.PCI_Interrupts;
with AxiomOS.HAL.Clock;
with AxiomOS.HAL.CPU;
with AxiomOS.HAL.Interrupts;
with AxiomOS.Raw;
package body AxiomOS.Drivers.Virtio_Entropy is
   use type U8, U16, U32, U64;
   Config, Common, Notify : U64 := 0;
   ISR, MSI_Capability, MSI_Table : U64 := 0;
   Buffer : DMA.Coherent_Buffer;
   Ready : Boolean := False;
   IRQ_Mode : Boolean := False;
   IRQ_Completed : Boolean := False with Atomic;
   Sequence : U16;
   Depth : constant := 8;
   Available_Offset : constant := 128;
   Used_Offset : constant := 256;
   Data_Offset : constant := 512;

   function Common_Address return U64 is (Common);
   function Notify_Address return U64 is (Notify);
   function Interrupt_Table_Address return U64 is (MSI_Table);
   function Interrupt_Status_Address return U64 is (if HAL.Interrupts.Block_Uses_Line then ISR else 0);

   function Interrupt_Handler return Boolean is
   begin
      if HAL.Interrupts.Block_Uses_Line and then (Raw.Load8 (ISR) and 1) = 0 then return False; end if;
      DMA.Sync_For_CPU;
      if Raw.Load16 (DMA.CPU_Address (Buffer) + Used_Offset + 2) /= Sequence then IRQ_Completed := True; end if;
      return False;
   end Interrupt_Handler;

   procedure Enable_Interrupts (Hardware_Id : U64; Result : out Status) is
   begin
      if not Ready then Result := IO_Error; return; end if;
      if IRQ_Mode then Result := Success; return; end if;
      PCI_Interrupts.Enable_Queue (Config, Common, ISR, MSI_Capability, MSI_Table, Hardware_Id,
                                   Interrupt_Handler'Access, Result);
      IRQ_Mode := Result = Success;
      if IRQ_Mode then
         Raw.Store16 (DMA.CPU_Address (Buffer) + Available_Offset, 0);
         DMA.Sync_For_Device;
      end if;
   end Enable_Interrupts;

   procedure Reset (Result : out Status) is
      Started : constant U64 := HAL.Clock.Now;
   begin
      Ready := False;
      Result := Success;
      if Common = 0 then return; end if;
      if IRQ_Mode then
         PCI_Interrupts.Disable_Queue (Config, MSI_Capability, Interrupt_Handler'Access);
         IRQ_Mode := False;
      end if;
      Raw.Store8 (Common + 20, 0);
      HAL.CPU.IO_Fence;
      while Raw.Load8 (Common + 20) /= 0 loop
         if HAL.Clock.Now - Started >= 1_000_000 then Result := Timed_Out; return; end if;
         HAL.CPU.Pause;
      end loop;
      Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) and not U16 (4));
   end Reset;

   procedure Stop (Pages : in out Memory.Physical.Allocator; Result : out Status) is
   begin
      Reset (Result);
      if Result = Success then DMA.Release_After_Stop (Pages, Buffer, Result); end if;
      if Result = Success then Config := 0; Common := 0; Notify := 0; ISR := 0; MSI_Table := 0; end if;
   end Stop;

   procedure Start (Config : U64; Pages : in out Memory.Physical.Allocator; Result : out Status) is
      Device_Config, Notify_Size, Notify_Offset, Bus : U64;
      Multiplier : U32;
      procedure Fail (Error : Status) is
      begin
         Stop (Pages, Result);
         if Result = Success then Result := Error; end if;
      end Fail;
   begin
      Result := Busy;
      if Common /= 0 then return; end if;
      PCI.Virtio_Resources (Config, Common, Notify, Device_Config, ISR, Multiplier, Notify_Size, Result);
      if Result /= Success then Common := 0; return; end if;
      Virtio_Entropy.Config := Config;
      Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) or 16#0402#);
      if not HAL.Interrupts.Block_Uses_Line and then HAL.Interrupts.Block_Supported then
         PCI.Find_MSIX (Config, MSI_Capability, MSI_Table, Result);
         if Result /= Success and then Result /= Unsupported then Fail (Result); return; end if;
      end if;
      Reset (Result);
      if Result /= Success then return; end if;
      Raw.Store8 (Common + 20, 1);
      Raw.Store8 (Common + 20, 3);
      Raw.Store32 (Common, 1);
      if (Raw.Load32 (Common + 4) and 1) = 0 then Fail (Unsupported); return; end if;
      Raw.Store32 (Common + 8, 0);
      Raw.Store32 (Common + 12, 0);
      Raw.Store32 (Common + 8, 1);
      Raw.Store32 (Common + 12, 1);
      Raw.Store8 (Common + 20, 11);
      if (Raw.Load8 (Common + 20) and 8) = 0 then Fail (Unsupported); return; end if;
      Raw.Store16 (Common + 22, 0);
      if Raw.Load16 (Common + 24) < Depth then Fail (Unsupported); return; end if;
      Raw.Store16 (Common + 24, Depth);
      Notify_Offset := U64 (Raw.Load16 (Common + 30)) * U64 (Multiplier);
      if Notify_Offset > Notify_Size - 2 then Fail (Corrupt); return; end if;
      Notify := Notify + Notify_Offset;
      DMA.Allocate_Identity (Pages, 1, Page_Size, U64'Last, Buffer, Result);
      if Result /= Success then Fail (Result); return; end if;
      Bus := DMA.Bus_Address (Buffer);
      Raw.Store16 (DMA.CPU_Address (Buffer) + Available_Offset, 1);
      Raw.Store64 (Common + 32, Bus);
      Raw.Store64 (Common + 40, Bus + Available_Offset);
      Raw.Store64 (Common + 48, Bus + Used_Offset);
      Raw.Store16 (Common + 26, 16#FFFF#);
      Raw.Store16 (Common + 28, 1);
      DMA.Sync_For_Device;
      Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) or 4);
      Raw.Store8 (Common + 20, 15);
      Sequence := 0;
      Ready := True;
   end Start;

   procedure Read (Data : out Sample; Count : out Natural; Result : out Status) is
      Base : constant U64 := DMA.CPU_Address (Buffer);
      Started, Entry_Address : U64;
      Length : U32;
   begin
      Data := (others => 0);
      Count := 0;
      Result := IO_Error;
      if not Ready then return; end if;
      Raw.Store64 (Base, DMA.Bus_Address (Buffer) + Data_Offset);
      Raw.Store32 (Base + 8, Sample'Length);
      Raw.Store16 (Base + 12, 2);
      Raw.Store16 (Base + Available_Offset + 4 + U64 (Sequence mod Depth) * 2, 0);
      IRQ_Completed := False;
      DMA.Sync_For_Device;
      Raw.Store16 (Base + Available_Offset + 2, Sequence + 1);
      DMA.Sync_For_Device;
      Raw.Store16 (Notify, 0);
      Started := HAL.Clock.Now;
      loop
         if IRQ_Mode then
            HAL.Interrupts.Block_Wait_Window;
            exit when IRQ_Completed;
         else
            exit when Raw.Load16 (Base + Used_Offset + 2) /= Sequence;
         end if;
         if HAL.Clock.Now - Started >= 1_000_000 then Ready := False; Result := Timed_Out; return; end if;
         HAL.CPU.Pause;
      end loop;
      DMA.Sync_For_CPU;
      Entry_Address := Base + Used_Offset + 4 + U64 (Sequence mod Depth) * 8;
      Length := Raw.Load32 (Entry_Address + 4);
      if Raw.Load16 (Base + Used_Offset + 2) /= Sequence + 1 or else Raw.Load32 (Entry_Address) /= 0 or else
        Length not in 1 .. Sample'Length then Ready := False; Result := Corrupt; return; end if;
      Sequence := Sequence + 1;
      Count := Natural (Length);
      Raw.Copy (Raw.Number (Data'Address), Base + Data_Offset, U64 (Length));
      Result := Success;
   end Read;
end AxiomOS.Drivers.Virtio_Entropy;
