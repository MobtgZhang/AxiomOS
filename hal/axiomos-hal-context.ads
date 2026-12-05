with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.HAL.Context is
   type Local_State is limited record
      Saved_Stack, Trap_Stack, Logical_CPU : U64 := 0;
   end record with Convention => C;
   procedure Initialize (Kernel_Stack, CPU : U64; Local : aliased in out Local_State; Result : out Status);
   function CPU_Index return U64
     with Import, Convention => C, External_Name => "axiom_context_cpu";
   Max_User_Frame : constant := 272;
   type Extended_Frame is new Bytes (1 .. 528) with Alignment => 16;
   function Enable_Extended return U64
     with Import, Convention => C, External_Name => "axiom_extended_enable";
   procedure Initialize_Extended (Frame : U64)
     with Import, Convention => C, External_Name => "axiom_extended_init";
   procedure Save_Extended (Frame : U64)
     with Import, Convention => C, External_Name => "axiom_extended_save";
   procedure Restore_Extended (Frame : U64)
     with Import, Convention => C, External_Name => "axiom_extended_restore";
   procedure Switch_Kernel (Save_To, Resume_At : U64)
     with Import, Convention => C, External_Name => "axiom_switch_kernel";
   procedure Start_Kernel (Save_To, Stack_Top, Entry_Point : U64)
     with Import, Convention => C, External_Name => "axiom_start_kernel";
   procedure Enable_Kernel_IRQs
     with Import, Convention => C, External_Name => "axiom_enable_kernel_irqs";
   type Data_Fault is (Other_Fault, Read_Miss, Write_Miss);
   function Decode_Data_Fault (Cause : U64) return Data_Fault;
   Preempted : constant U64 := U64'Last;
   Parked : constant U64 := 16#8000_0000_0000_0000#;
   Device_Ready : constant U64 := 16#8000_0000_0000_0001#;
   function Enter_User (Entry_Point, Stack_Top : U64; Saved_Frame, Argument : U64 := 0) return U64
     with Import, Convention => C, External_Name => "axiom_enter_user";
   procedure Set_User_Return (Frame, Value : U64)
     with Import, Convention => C, External_Name => "axiom_set_user_return";
   procedure Leave_User (Exit_Code : U64)
     with Import, Convention => C, External_Name => "axiom_leave_user", No_Return;
end AxiomOS.HAL.Context;
