with Interfaces;
with AxiomOS.Raw;
with AxiomOS.SMP;
package body AxiomOS.HAL.Context is
   use type U64;
   function Decode_Data_Fault (Cause : U64) return Data_Fault is
     (if (Cause and not U64 (2)) /= 4 then Other_Fault
      elsif (Cause and 2) /= 0 then Write_Miss else Read_Miss);
   type CPU_Tables is record
      GDT : aliased Bytes (0 .. 55);
      TSS : aliased Bytes (0 .. 103);
      IDT : aliased Bytes (0 .. 4095);
      GDT_Pointer, IDT_Pointer : aliased Bytes (0 .. 9);
   end record with Alignment => 16;
   Tables : array (SMP.CPU_Index) of CPU_Tables;
   Syscall_Stub : aliased U8 with Import, External_Name => "axiom_syscall_stub";
   Fault_Stub : aliased U8 with Import, External_Name => "axiom_fault_stub";
   Page_Fault_Stub : aliased U8 with Import, External_Name => "axiom_page_fault_stub";
   Timer_Stub : aliased U8 with Import, External_Name => "axiom_timer_interrupt";
   Block_Stub : aliased U8 with Import, External_Name => "axiom_block_interrupt";
   Shootdown_Stub : aliased U8 with Import, External_Name => "axiom_shootdown_interrupt";
   Spurious_Stub : aliased U8 with Import, External_Name => "axiom_spurious_interrupt";
   Device_Fault_Stub : aliased U8 with Import, External_Name => "axiom_device_fault_stub";
   procedure Load_Tables (GDT, IDT, Local : U64)
     with Import, Convention => C, External_Name => "axiom_load_tables";
   procedure Bind_Local (Local : U64)
     with Import, Convention => C, External_Name => "axiom_context_bind";
   procedure Rebind (Kernel_Stack, CPU : U64; Local : aliased in out Local_State) is
      TSS : Bytes renames Tables (SMP.CPU_Index (CPU)).TSS;
   begin
      Local.Trap_Stack := Kernel_Stack;
      Local.Logical_CPU := CPU;
      Raw.Store64 (Raw.Number (TSS'Address) + 4, Kernel_Stack);
      Bind_Local (Raw.Number (Local'Address));
   end Rebind;
   procedure Initialize (Kernel_Stack, CPU : U64; Local : aliased in out Local_State; Result : out Status) is
      Descriptors : CPU_Tables renames Tables (SMP.CPU_Index (CPU));
      GDT : Bytes renames Descriptors.GDT;
      TSS : Bytes renames Descriptors.TSS;
      IDT : Bytes renames Descriptors.IDT;
      GDT_Pointer : Bytes renames Descriptors.GDT_Pointer;
      IDT_Pointer : Bytes renames Descriptors.IDT_Pointer;
      Base : constant U64 := Raw.Number (GDT'Address);
      T : constant U64 := Raw.Number (TSS'Address);
      D : U64;
      procedure Gate (Vector : Natural; Handler : U64; Attributes : U8) is
         P : constant U64 := Raw.Number (IDT'Address) + U64 (Vector) * 16;
      begin
         Raw.Store16 (P, U16 (Handler and 16#FFFF#));
         Raw.Store16 (P + 2, 8);
         Raw.Store8 (P + 5, Attributes);
         Raw.Store16 (P + 6, U16 (Interfaces.Shift_Right (Handler, 16) and 16#FFFF#));
         Raw.Store32 (P + 8, U32 (Interfaces.Shift_Right (Handler, 32)));
      end Gate;
   begin
      Raw.Zero (Base, 56);
      Raw.Zero (T, 104);
      Raw.Zero (Raw.Number (IDT'Address), 4096);
      Raw.Store64 (Base + 8, 16#00AF9A000000FFFF#);
      Raw.Store64 (Base + 16, 16#00CF92000000FFFF#);
      Raw.Store64 (Base + 24, 16#00CFF2000000FFFF#);
      Raw.Store64 (Base + 32, 16#00AFFA000000FFFF#);
      D := 103 or Interfaces.Shift_Left (T and 16#FFFFFF#, 16) or
        16#0000890000000000# or Interfaces.Shift_Left (T and 16#FF000000#, 32);
      Raw.Store64 (Base + 40, D);
      Raw.Store64 (Base + 48, Interfaces.Shift_Right (T, 32));
      Raw.Store64 (T + 4, Kernel_Stack);
      Raw.Store16 (T + 102, 104);
      for I in 0 .. 255 loop Gate (I, Raw.Number (Fault_Stub'Address), 16#8E#); end loop;
      Gate (7, Raw.Number (Device_Fault_Stub'Address), 16#8E#);
      Gate (14, Raw.Number (Page_Fault_Stub'Address), 16#8E#);
      Gate (16#40#, Raw.Number (Timer_Stub'Address), 16#8E#);
      Gate (16#41#, Raw.Number (Block_Stub'Address), 16#8E#);
      Gate (16#42#, Raw.Number (Shootdown_Stub'Address), 16#8E#);
      Gate (16#80#, Raw.Number (Syscall_Stub'Address), 16#EE#);
      Gate (16#FF#, Raw.Number (Spurious_Stub'Address), 16#8E#);
      Raw.Store16 (Raw.Number (GDT_Pointer'Address), 55);
      Raw.Store64 (Raw.Number (GDT_Pointer'Address) + 2, Base);
      Raw.Store16 (Raw.Number (IDT_Pointer'Address), 4095);
      Raw.Store64 (Raw.Number (IDT_Pointer'Address) + 2, Raw.Number (IDT'Address));
      Local.Trap_Stack := Kernel_Stack;
      Local.Logical_CPU := CPU;
      Load_Tables (Raw.Number (GDT_Pointer'Address), Raw.Number (IDT_Pointer'Address), Raw.Number (Local'Address));
      Result := Success;
   end Initialize;
end AxiomOS.HAL.Context;
