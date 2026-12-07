with AxiomOS.Drivers.PCI;
with AxiomOS.Drivers.PCI_Interrupts;
with AxiomOS.Drivers.DMA;
with AxiomOS.HAL.CPU;
with AxiomOS.HAL.Clock;
with AxiomOS.HAL.Interrupts;
with AxiomOS.SMP.Locks;
with AxiomOS.Raw;
package body AxiomOS.Drivers.Virtio_Block is
   use type U8, U16, U32, U64;
   Common, Notify, DMA, Length : U64;
   package DMA_Buffers renames Drivers.DMA;
   Queue_DMA : DMA_Buffers.Coherent_Buffer;
   Config, ISR, MSI_Capability, MSI_Table : U64;
   IRQ_Sequence : U32 with Atomic;
   IRQ_Completed : U32;
   IRQ_Mode : Boolean;
   Available_Index : U16;
   Used_Index : U16 with Atomic;
   Ready : Boolean;
   Can_Write : Boolean;
   Queue_Lock : SMP.Locks.Spinlock;
   Last_Ticket : Request_Ticket := Invalid_Ticket;
   Queue_Size : constant := 8;
   type Slot_Index is range 0 .. Async_Depth - 1;
   type Completion is record
      Started : U64;
      IRQ : U32;
      Uses_IRQ : Boolean;
      Expected_Written : U32;
      Payload_Length : Natural;
   end record;
   type Async_Request is record
      Ticket : Request_Ticket := Invalid_Ticket;
      Operation : U32;
      Transfer : Completion;
      Outcome : Status;
   end record;
   Requests : array (Slot_Index) of Async_Request;
   Active_Count : Natural := 0 with Atomic;
   Completion_CPU : U64 := 0 with Atomic;
   Completion_Hardware_Id : U64 := 0 with Atomic;
   Wake_On_IRQ : Boolean := False with Atomic;
   Flush_Active : Boolean := False;
   IRQ_Used_Index : U16 with Atomic;
   Request_In : constant U32 := 0;
   Request_Out : constant U32 := 1;
   Request_Flush : constant U32 := 4;
   Feature_RO : constant U32 := 2 ** 5;
   Feature_Flush : constant U32 := 2 ** 9;
   function Capacity return U64 is (Length);
   function Common_Address return U64 is (Common);
   function Notify_Address return U64 is (Notify);
   function Config_Address return U64 is (Config);
   function Interrupt_Table_Address return U64 is (MSI_Table);
   function Interrupt_Status_Address return U64 is (if HAL.Interrupts.Block_Uses_Line then ISR else 0);
   function Interrupt_Completions return U32 is (IRQ_Completed);
   function Writable return Boolean is (Ready and Can_Write);
   function Payload_Offset (Slot : Slot_Index) return U64 is (4096 * (1 + U64 (Slot)));
   function Header_Offset (Slot : Slot_Index) return U64 is (512 + 64 * U64 (Slot));
   function Used_Entry (Index : U16) return U64 is (DMA + 260 + U64 (Index mod Queue_Size) * 8);
   function Interrupt_Handler return Boolean is
      Observed : U16;
      Cursor : constant U16 := Used_Index;
      Owner : constant U64 := Completion_CPU;
      Sent : Boolean;
      pragma Unreferenced (Sent);
   begin
      if HAL.Interrupts.Block_Uses_Line and then (Raw.Load8 (ISR) and 1) = 0 then return False; end if;
      Observed := Raw.Load16 (DMA + 258);
      DMA_Buffers.Sync_For_CPU;
      if Observed = Cursor then return False; end if;
      IRQ_Sequence := IRQ_Sequence + 1;
      if Active_Count = 0 then return False; end if;
      IRQ_Used_Index := Observed;
      if not Wake_On_IRQ then return False; end if;
      if Owner = HAL.CPU.Local_Index then return True; end if;
      HAL.CPU.Fence;
      Sent := HAL.Interrupts.Send_Reschedule (Owner, Completion_Hardware_Id);
      return False;
   end Interrupt_Handler;

   procedure Set_Completion_Owner (CPU, Hardware_Id : U64; Result : out Status) is
   begin
      SMP.Locks.Acquire (Queue_Lock);
      Result := Busy;
      if Active_Count = 0 and then HAL.Interrupts.Block_Is_Destination then
         IRQ_Used_Index := Used_Index;
         Completion_Hardware_Id := Hardware_Id;
         Completion_CPU := CPU;
         Result := Success;
      end if;
      SMP.Locks.Release (Queue_Lock);
   end Set_Completion_Owner;

   procedure Mask_Interrupts is
   begin
      if IRQ_Mode then
         PCI_Interrupts.Disable_Queue (Config, MSI_Capability, Interrupt_Handler'Access);
         IRQ_Mode := False;
      end if;
   end Mask_Interrupts;

   procedure Enable_Interrupts (Hardware_Id : U64; Result : out Status) is
   begin
      SMP.Locks.Acquire (Queue_Lock);
      if not Ready then Result := IO_Error;
      elsif IRQ_Mode then Result := Success;
      else
         PCI_Interrupts.Enable_Queue (Config, Common, ISR, MSI_Capability, MSI_Table, Hardware_Id,
                                      Interrupt_Handler'Access, Result);
         IRQ_Mode := Result = Success;
         if IRQ_Mode then Raw.Store16 (DMA + 128, 0); HAL.CPU.IO_Fence; end if;
      end if;
      SMP.Locks.Release (Queue_Lock);
   end Enable_Interrupts;

   procedure Reset (Result : out Status) is
      First : constant U64 := HAL.Clock.Now;
   begin
      Ready := False;
      Mask_Interrupts;
      if Common = 0 then Result := Success; return; end if;
      Raw.Store8 (Common + 20, 0); HAL.CPU.IO_Fence;
      while Raw.Load8 (Common + 20) /= 0 loop
         if HAL.Clock.Now - First >= 1_000_000 then Result := Timed_Out; return; end if;
         HAL.CPU.Pause;
      end loop;
      HAL.CPU.IO_Fence; Result := Success;
   end Reset;
   procedure Shutdown (Pages : in out Memory.Physical.Allocator; Result : out Status) is
   begin
      SMP.Locks.Acquire (Queue_Lock);
      if Active_Count /= 0 then Result := Busy;
      else Reset (Result); end if;
      if Result = Success then
         if Config /= 0 and then Common /= 0 then
            Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) and not U16 (4));
         end if;
         DMA_Buffers.Release_After_Stop (Pages, Queue_DMA, Result);
         DMA := DMA_Buffers.CPU_Address (Queue_DMA);
         Length := 0;
      end if;
      SMP.Locks.Release (Queue_Lock);
   end Shutdown;
   procedure Initialize (PCI_Config : U64;
                         Pages : in out Memory.Physical.Allocator; Result : out Status) is
      Device_Config, Notify_Size, Notify_Offset : U64;
      Multiplier : U32;
      Features : U32;
      Generation : U8;
      Stable : Boolean := False;
      procedure Fail (Error : Status) is
         S : Status;
      begin
         Reset (S);
         if S = Success then
            Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) and not U16 (4));
            DMA_Buffers.Release_After_Stop (Pages, Queue_DMA, S);
            DMA := DMA_Buffers.CPU_Address (Queue_DMA);
         end if;
         Length := 0; Result := Error;
      end Fail;
   begin
      if DMA /= 0 then Result := Busy; return; end if;
      SMP.Locks.Initialize (Queue_Lock);
      Ready := False; Length := 0; Available_Index := 0; Used_Index := 0;
      Can_Write := False; IRQ_Completed := 0; MSI_Table := 0;
      Config := PCI_Config;
      PCI.Virtio_Resources (Config, Common, Notify, Device_Config, ISR, Multiplier, Notify_Size, Result,
                            Min_Device_Config => 8);
      if Result /= Success then return; end if;
      if HAL.Interrupts.Block_Uses_Line then
         Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) or 16#0400#);
      elsif HAL.Interrupts.Block_Supported then
         PCI.Find_MSIX (Config, MSI_Capability, MSI_Table, Result);
         if Result /= Success and then Result /= Unsupported then return; end if;
      end if;
      Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) or 2);
      Reset (Result);
      if Result /= Success then return; end if;
      Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) and not U16 (4));
      Raw.Store8 (Common + 20, 1); Raw.Store8 (Common + 20, 3);
      Raw.Store32 (Common, 1);
      if (Raw.Load32 (Common + 4) and 1) = 0 then Fail (Unsupported); return; end if;
      Raw.Store32 (Common, 0);
      Features := Raw.Load32 (Common + 4) and (Feature_RO or Feature_Flush);
      Can_Write := Features = Feature_Flush;
      Raw.Store32 (Common + 8, 0); Raw.Store32 (Common + 12, Features);
      Raw.Store32 (Common + 8, 1); Raw.Store32 (Common + 12, 1);
      Raw.Store8 (Common + 20, 11);
      if (Raw.Load8 (Common + 20) and 8) = 0 then Fail (Unsupported); return; end if;
      Raw.Store16 (Common + 22, 0);
      if Raw.Load16 (Common + 24) < Queue_Size then Fail (Unsupported); return; end if;
      Raw.Store16 (Common + 24, Queue_Size);
      Notify_Offset := U64 (Raw.Load16 (Common + 30)) * U64 (Multiplier);
      if Notify_Offset > Notify_Size - 2 then Fail (Corrupt); return; end if;
      Notify := Notify + Notify_Offset;
      DMA_Buffers.Allocate_Identity (Pages, 3, Page_Size, U64'Last, Queue_DMA, Result);
      if Result /= Success then Fail (Result); return; end if;
      DMA := DMA_Buffers.CPU_Address (Queue_DMA);
      Raw.Store16 (DMA + 128, 1); -- avail: suppress interrupts, poll used ring
      Raw.Store64 (Common + 32, DMA_Buffers.Bus_Address (Queue_DMA));
      Raw.Store64 (Common + 40, DMA_Buffers.Bus_Address (Queue_DMA) + 128);
      Raw.Store64 (Common + 48, DMA_Buffers.Bus_Address (Queue_DMA) + 256);
      Raw.Store16 (Common + 26, 16#FFFF#);
      Raw.Store16 (Common + 28, 1);
      -- VirtIO requires config_generation to bracket multiword config reads.
      for Attempt in 1 .. 32 loop
         Generation := Raw.Load8 (Common + 21); HAL.CPU.Fence;
         Length := U64 (Raw.Load32 (Device_Config)) + U64 (Raw.Load32 (Device_Config + 4)) * 2 ** 32;
         HAL.CPU.Fence;
         if Generation = Raw.Load8 (Common + 21) then Stable := True; exit; end if;
      end loop;
      if not Stable then Fail (Busy); return; end if;
      if Length > U64'Last / 512 then Fail (Corrupt); return; end if;
      Length := Length * 512;
      if Length < 1024 then Fail (Corrupt); return; end if;
      DMA_Buffers.Sync_For_Device;
      Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) or 4);
      Raw.Store8 (Common + 20, 15);
      Ready := True; Result := Success;
   end Initialize;
   procedure Publish (Operation : U32; LBA : U64; Payload_Length : Natural; Request : out Completion;
                      Slot : Slot_Index := Slot_Index'First; Asynchronous : Boolean := False) is
      Head : constant U16 := U16 (Slot) * 3;
      Descriptors : constant U64 := DMA + U64 (Head) * 16;
      Header : constant U64 := Header_Offset (Slot);
      Bus : constant U64 := DMA_Buffers.Bus_Address (Queue_DMA);
   begin
      Request.Uses_IRQ := IRQ_Mode and then (Asynchronous or else HAL.Interrupts.Block_Is_Destination);
      Request.IRQ := IRQ_Sequence;
      Request.Expected_Written := (if Operation = Request_In then U32 (Payload_Length) + 1 else 1);
      Request.Payload_Length := Payload_Length;
      if IRQ_Mode then Raw.Store16 (DMA + 128, (if Request.Uses_IRQ then 0 else 1)); end if;
      Raw.Store32 (DMA + Header, Operation);
      Raw.Store32 (DMA + Header + 4, 0); Raw.Store64 (DMA + Header + 8, LBA);
      Raw.Store8 (DMA + Header + 32, 16#FF#);
      Raw.Store64 (Descriptors, Bus + Header); Raw.Store32 (Descriptors + 8, 16);
      Raw.Store16 (Descriptors + 12, 1);
      Raw.Store16 (Descriptors + 14, Head + (if Operation = Request_Flush then 2 else 1));
      if Operation /= Request_Flush then
         Raw.Store64 (Descriptors + 16, Bus + Payload_Offset (Slot));
         Raw.Store32 (Descriptors + 24, U32 (Payload_Length));
         Raw.Store16 (Descriptors + 28, (if Operation = Request_In then 3 else 1));
         Raw.Store16 (Descriptors + 30, Head + 2);
      end if;
      Raw.Store64 (Descriptors + 32, Bus + Header + 32); Raw.Store32 (Descriptors + 40, 1);
      Raw.Store16 (Descriptors + 44, 2); Raw.Store16 (Descriptors + 46, 0);
      Raw.Store16 (DMA + 132 + U64 (Available_Index mod Queue_Size) * 2, Head);
      Request.Started := HAL.Clock.Now;
      DMA_Buffers.Sync_For_Device;
      Available_Index := Available_Index + 1;
      Raw.Store16 (DMA + 130, Available_Index);
      DMA_Buffers.Sync_For_Device; Raw.Store16 (Notify, 0);
   end Publish;

   function Check_Completion (Slot : Slot_Index; Index : U16; Expected_Written : U32) return Status is
   begin
      if Raw.Load8 (DMA + Header_Offset (Slot) + 32) /= 0 then return IO_Error;
      elsif Raw.Load32 (Used_Entry (Index) + 4) /= Expected_Written then return Corrupt;
      else return Success; end if;
   end Check_Completion;

   procedure Try_Complete (Request : in out Completion; Result : out Status) is
      Observed_IRQ : U32 := Request.IRQ;
      Complete : Boolean := False;
   begin
      if Request.Uses_IRQ then
         HAL.Interrupts.Block_Wait_Window;
         Observed_IRQ := IRQ_Sequence;
      end if;
      if not Request.Uses_IRQ or else Observed_IRQ /= Request.IRQ then
         DMA_Buffers.Sync_For_CPU;
         Complete := Raw.Load16 (DMA + 258) /= Used_Index;
         Request.IRQ := Observed_IRQ;
      end if;
      if not Complete then
         if HAL.Clock.Now - Request.Started >= 5_000_000 then Ready := False; Result := Timed_Out;
         else Result := Would_Block; end if;
         return;
      end if;
      DMA_Buffers.Sync_For_CPU;
      if Raw.Load16 (DMA + 258) /= Used_Index + 1 or else
        Raw.Load32 (Used_Entry (Used_Index)) /= 0 then
         Ready := False; Result := Corrupt; return;
      end if;
      Used_Index := Used_Index + 1;
      if Request.Uses_IRQ then IRQ_Completed := IRQ_Completed + 1; end if;
      Result := Check_Completion (Slot_Index'First, Used_Index - 1, Request.Expected_Written);
      if Result = Corrupt then Ready := False; end if;
   end Try_Complete;

   procedure Submit (Operation : U32; LBA : U64; Result : out Status) is
      Request : Completion;
   begin
      Publish (Operation, LBA, (if Operation = Request_Flush then 0 else Sector_Size), Request);
      loop
         Try_Complete (Request, Result);
         exit when Result /= Would_Block;
         HAL.CPU.Pause;
      end loop;
   end Submit;

   function Can_Park_IO return Boolean is
     (IRQ_Mode and then HAL.CPU.Local_Index = Completion_CPU);

   function Interrupts_Enabled return Boolean is (IRQ_Mode);

   function Request_Signalled (Ticket : Request_Ticket) return Boolean is
     (Ticket /= Invalid_Ticket and then Can_Park_IO and then
      (for some Request of Requests => Request.Ticket = Ticket and then
        (Request.Outcome /= Would_Block or else IRQ_Used_Index - Used_Index in 1 .. U16 (Active_Count))));

   function Request_Timed_Out (Ticket : Request_Ticket) return Boolean is
   begin
      if Ticket /= Invalid_Ticket and then Can_Park_IO then
         for Request of Requests loop
            if Request.Ticket = Ticket then
               return not Ready or else HAL.Clock.Now - Request.Transfer.Started >= 5_000_000;
            end if;
         end loop;
      end if;
      return False;
   end Request_Timed_Out;

   procedure Start_Request (Operation : U32; LBA : U64; Payload_Length : Natural; Source : U64;
                            Ticket : out Request_Ticket; Result : out Status; Wake_Scheduler : Boolean) is
      Slot : Slot_Index := Slot_Index'First;
   begin
      Ticket := Invalid_Ticket;
      SMP.Locks.Acquire (Queue_Lock);
      if not Ready then Result := IO_Error;
      elsif not Can_Park_IO then Result := Unsupported;
      elsif Active_Count = Requests'Length or else Flush_Active or else
        (Operation = Request_Flush and then Active_Count /= 0) then Result := Busy;
      elsif Operation /= Request_In and then not Can_Write then Result := Permission_Denied;
      elsif Operation /= Request_Flush and then
        (Payload_Length not in Sector_Size .. Max_Request_Bytes or else Payload_Length mod Sector_Size /= 0 or else
         LBA >= Length / Sector_Size or else U64 (Payload_Length / Sector_Size) > Length / Sector_Size - LBA)
      then Result := Invalid_Argument;
      elsif Last_Ticket = Request_Ticket'Last then Result := No_Space;
      else
         if Active_Count = 0 then
            IRQ_Used_Index := Used_Index;
            Wake_On_IRQ := False;
         end if;
         if Wake_Scheduler then Wake_On_IRQ := True; end if;
         for Candidate in Requests'Range loop
            if Requests (Candidate).Ticket = Invalid_Ticket then Slot := Candidate; exit; end if;
         end loop;
         Last_Ticket := Last_Ticket + 1;
         if Operation = Request_Out then Raw.Copy (DMA + Payload_Offset (Slot), Source, U64 (Payload_Length)); end if;
         Requests (Slot) := (Last_Ticket, Operation, (others => <>), Would_Block);
         Active_Count := Active_Count + 1;
         Flush_Active := Operation = Request_Flush;
         Ticket := Last_Ticket;
         Publish (Operation, LBA, Payload_Length, Requests (Slot).Transfer, Slot, Asynchronous => True);
         Result := Success;
      end if;
      SMP.Locks.Release (Queue_Lock);
   end Start_Request;

   procedure Start_Read (LBA : U64; Ticket : out Request_Ticket; Result : out Status;
                         Wake_Scheduler : Boolean := False; Length : Positive := Sector_Size) is
   begin
      Start_Request (Request_In, LBA, Length, 0, Ticket, Result, Wake_Scheduler);
   end Start_Read;

   procedure Start_Write (LBA : U64; Buffer : Bytes; Ticket : out Request_Ticket; Result : out Status;
                          Wake_Scheduler : Boolean := False) is
   begin
      Start_Request (Request_Out, LBA, Buffer'Length, Raw.Number (Buffer'Address), Ticket, Result, Wake_Scheduler);
   end Start_Write;

   procedure Start_Flush (Ticket : out Request_Ticket; Result : out Status; Wake_Scheduler : Boolean := False) is
   begin
      Start_Request (Request_Flush, 0, 0, 0, Ticket, Result, Wake_Scheduler);
   end Start_Flush;

   procedure Drain_Async is
      Observed : U16;
      Head : U32;
   begin
      HAL.Interrupts.Block_Wait_Window;
      Observed := IRQ_Used_Index;
      DMA_Buffers.Sync_For_CPU;
      if Observed - Used_Index > U16 (Active_Count) then return; end if;
      while Used_Index /= Observed loop
         Head := Raw.Load32 (Used_Entry (Used_Index));
         if Head mod 3 /= 0 or else Head / 3 > U32 (Slot_Index'Last) then Ready := False; return; end if;
         declare
            Request : Async_Request renames Requests (Slot_Index (Head / 3));
         begin
            if Request.Ticket = Invalid_Ticket or else Request.Outcome /= Would_Block then
               Ready := False; return;
            end if;
            Request.Outcome := Check_Completion (Slot_Index (Head / 3), Used_Index, Request.Transfer.Expected_Written);
            Used_Index := Used_Index + 1;
            IRQ_Completed := IRQ_Completed + 1;
            if Request.Outcome = Corrupt then Ready := False; return; end if;
         end;
      end loop;
   end Drain_Async;

   procedure Collect (Ticket : Request_Ticket; Buffer : out Bytes; Result : out Status) is
   begin
      Buffer := (others => 0);
      SMP.Locks.Acquire (Queue_Lock);
      Result := Bad_Handle;
      if Ticket /= Invalid_Ticket then
         for Slot in Requests'Range loop
            declare
               Request : Async_Request renames Requests (Slot);
            begin
               if Request.Ticket = Ticket then
                  if not Can_Park_IO then Result := Unsupported;
                  elsif Request.Operation = Request_In and then Buffer'Length < Request.Transfer.Payload_Length then
                     Result := Invalid_Argument;
                  else
                     if Ready then
                        Drain_Async;
                        Result := (if Ready then Request.Outcome else Corrupt);
                     else
                        Result := IO_Error;
                     end if;
                     if Result = Would_Block then
                        if HAL.Clock.Now - Request.Transfer.Started >= 5_000_000 then
                           Ready := False; Result := Timed_Out;
                        end if;
                     end if;
                     if Result /= Would_Block then
                        if Result = Success and then Request.Operation = Request_In then
                           Raw.Copy (Raw.Number (Buffer'Address), DMA + Payload_Offset (Slot),
                                     U64 (Request.Transfer.Payload_Length));
                        end if;
                        if Request.Operation = Request_Flush then Flush_Active := False; end if;
                        Request.Ticket := Invalid_Ticket;
                        Active_Count := Active_Count - 1;
                     end if;
                  end if;
                  exit;
               end if;
            end;
         end loop;
      end if;
      SMP.Locks.Release (Queue_Lock);
   end Collect;

   procedure Read_Locked (Offset : U64; Buffer : out Bytes; Result : out Status) is
      Cursor : U64 := Offset;
      Done, Count : Natural := 0;
   begin
      Buffer := (others => 0); Result := IO_Error;
      if not Ready then return; end if;
      Result := Invalid_Argument;
      if Offset > Length or else U64 (Buffer'Length) > Length - Offset then return; end if;
      while Done < Buffer'Length loop
         Submit (Request_In, Cursor / 512, Result);
         if Result /= Success then return; end if;
         Count := Natural'Min (512 - Natural (Cursor mod 512), Buffer'Length - Done);
         Raw.Copy (Raw.Number (Buffer'Address) + U64 (Done), DMA + 4096 + Cursor mod 512, U64 (Count));
         Done := Done + Count; Cursor := Cursor + U64 (Count);
      end loop;
      Result := Success;
   end Read_Locked;
   procedure Read (Offset : U64; Buffer : out Bytes; Result : out Status) is
   begin
      SMP.Locks.Acquire (Queue_Lock);
      if Active_Count /= 0 then Buffer := (others => 0); Result := Busy;
      else Read_Locked (Offset, Buffer, Result); end if;
      SMP.Locks.Release (Queue_Lock);
   end Read;

   procedure Write_Locked (Offset : U64; Buffer : Bytes; Result : out Status) is
      Cursor : U64 := Offset;
      Done, Count : Natural := 0;
   begin
      Result := IO_Error;
      if not Ready then return; end if;
      Result := Permission_Denied;
      if not Can_Write then return; end if;
      Result := Invalid_Argument;
      if Offset > Length or else U64 (Buffer'Length) > Length - Offset then return; end if;
      while Done < Buffer'Length loop
         Count := Natural'Min (512 - Natural (Cursor mod 512), Buffer'Length - Done);
         if Count /= 512 then
            Submit (Request_In, Cursor / 512, Result);
            if Result /= Success then return; end if;
         end if;
         Raw.Copy (DMA + 4096 + Cursor mod 512, Raw.Number (Buffer'Address) + U64 (Done), U64 (Count));
         Submit (Request_Out, Cursor / 512, Result);
         if Result /= Success then return; end if;
         Done := Done + Count; Cursor := Cursor + U64 (Count);
      end loop;
      Result := Success;
   end Write_Locked;

   procedure Write (Offset : U64; Buffer : Bytes; Result : out Status) is
   begin
      SMP.Locks.Acquire (Queue_Lock);
      if Active_Count /= 0 then Result := Busy;
      else Write_Locked (Offset, Buffer, Result); end if;
      SMP.Locks.Release (Queue_Lock);
   end Write;

   procedure Flush (Result : out Status) is
   begin
      SMP.Locks.Acquire (Queue_Lock);
      if not Ready then Result := IO_Error;
      elsif Active_Count /= 0 then Result := Busy;
      elsif not Can_Write then Result := Permission_Denied;
      else Submit (Request_Flush, 0, Result); end if;
      SMP.Locks.Release (Queue_Lock);
   end Flush;
end AxiomOS.Drivers.Virtio_Block;
