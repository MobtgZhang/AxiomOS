with AxiomOS.Raw;
package body AxiomOS.HAL.Context is
   use type U64;
   function Decode_Data_Fault (Cause : U64) return Data_Fault is
     (case Cause is when 13 => Read_Miss, when 15 => Write_Miss, when others => Other_Fault);
   use type U64;
   procedure Setup (Local : U64)
     with Import, Convention => C, External_Name => "axiom_context_setup";
   procedure Bind_Local (Local : U64)
     with Import, Convention => C, External_Name => "axiom_context_bind";
   procedure Rebind (Kernel_Stack, CPU : U64; Local : aliased in out Local_State) is
   begin
      Local.Trap_Stack := Kernel_Stack - 16;
      Local.Logical_CPU := CPU;
      Raw.Store64 (Local.Trap_Stack, Raw.Number (Local'Address));
      Bind_Local (Raw.Number (Local'Address));
   end Rebind;
   procedure Initialize (Kernel_Stack, CPU : U64; Local : aliased in out Local_State; Result : out Status) is
   begin
      Local.Trap_Stack := Kernel_Stack - 16;
      Local.Logical_CPU := CPU;
      Raw.Store64 (Local.Trap_Stack, Raw.Number (Local'Address));
      Setup (Raw.Number (Local'Address));
      Result := Success;
   end Initialize;
end AxiomOS.HAL.Context;
