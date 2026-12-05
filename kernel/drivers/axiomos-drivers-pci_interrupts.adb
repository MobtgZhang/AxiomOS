with AxiomOS.HAL.CPU;
with AxiomOS.HAL.Interrupts;
with AxiomOS.Raw;
package body AxiomOS.Drivers.PCI_Interrupts is
   use type U8, U16, U32, U64;
   package IRQ renames HAL.Interrupts;
   Routes : array (1 .. 8) of Handler;
   Message_Address : U64 := 0;
   Message_Data : U32;

   procedure Enable_Queue (Config, Common, ISR, Capability, Table, Hardware_Id : U64;
                           Callback : not null Handler; Result : out Status) is
      Slot : Natural := 0;
      Control : U16;
      Stale : U8;
      pragma Unreferenced (Stale);
   begin
      Result := Unsupported;
      if not IRQ.Block_Supported then return; end if;
      for Index in Routes'Range loop
         if Routes (Index) = Callback then Result := Already_Exists; return; end if;
         if Slot = 0 and then Routes (Index) = null then Slot := Index; end if;
      end loop;
      if Slot = 0 then Result := No_Space; return; end if;

      if IRQ.Block_Uses_Line then
         if ISR = 0 then return; end if;
         IRQ.Block_Connect_Line (Config, Hardware_Id, Result);
         if Result /= Success then return; end if;
         Stale := Raw.Load8 (ISR);
         Routes (Slot) := Callback;
         HAL.CPU.IO_Fence;
         Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) and not U16 (16#0400#));
      else
         if Table = 0 or else Capability = 0 then return; end if;
         if Message_Address = 0 then IRQ.Block_Message (Message_Address, Message_Data); end if;
         if Message_Address = 0 then return; end if;
         Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) or 16#0400#);
         Control := Raw.Load16 (Capability + 2) or 16#C000#;
         Raw.Store16 (Capability + 2, Control);
         Raw.Store32 (Table + 12, 1);
         Raw.Store32 (Table, U32 (Message_Address mod 2 ** 32));
         Raw.Store32 (Table + 4, U32 (Message_Address / 2 ** 32));
         Raw.Store32 (Table + 8, Message_Data);
         Raw.Store16 (Common + 26, 0);
         if Raw.Load16 (Common + 26) /= 0 then
            Raw.Store16 (Capability + 2, Control and 16#7FFF#);
            Result := IO_Error;
            return;
         end if;
         Routes (Slot) := Callback;
         HAL.CPU.IO_Fence;
         Raw.Store32 (Table + 12, 0);
         Raw.Store16 (Capability + 2, Control and 16#BFFF#);
      end if;
      Result := Success;
   end Enable_Queue;

   procedure Disable_Queue (Config, Capability : U64; Callback : not null Handler) is
   begin
      if IRQ.Block_Uses_Line then
         Raw.Store16 (Config + 4, Raw.Load16 (Config + 4) or 16#0400#);
      else
         Raw.Store16 (Capability + 2, (Raw.Load16 (Capability + 2) or 16#4000#) and 16#7FFF#);
      end if;
      HAL.CPU.IO_Fence;
      for Entry_Callback of Routes loop
         if Entry_Callback = Callback then Entry_Callback := null; exit; end if;
      end loop;
   end Disable_Queue;

   function Dispatch return U64 with Export, Convention => C, External_Name => "axiom_pci_queue_irq";
   function Dispatch return U64 is
      Wake : U64 := 0;
   begin
      IRQ.Block_Acknowledge;
      for Callback of Routes loop
         if Callback /= null and then Callback.all then Wake := 1; end if;
      end loop;
      return Wake;
   end Dispatch;
end AxiomOS.Drivers.PCI_Interrupts;
