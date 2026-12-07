with AxiomOS.Raw;
package body AxiomOS.HAL.Context is
   use type U64;
   function Decode_Data_Fault (Cause : U64) return Data_Fault is
     (case (Cause / 2 ** 16) mod 64 is when 1 => Read_Miss, when 2 => Write_Miss, when others => Other_Fault);
   procedure Setup (Local : U64)
     with Import, Convention => C, External_Name => "axiom_context_setup";
   procedure Bind_Local (Local : U64)
     with Import, Convention => C, External_Name => "axiom_context_bind";
   procedure Rebind (Kernel_Stack, CPU : U64; Local : aliased in out Local_State) is
   begin
      Local.Trap_Stack := Kernel_Stack;
      Local.Logical_CPU := CPU;
      Bind_Local (Raw.Number (Local'Address));
   end Rebind;
   procedure Initialize (Kernel_Stack, CPU : U64; Local : aliased in out Local_State; Result : out Status) is
   begin
      Local.Trap_Stack := Kernel_Stack;
      Local.Logical_CPU := CPU;
      Setup (Raw.Number (Local'Address));
      Result := Success;
   end Initialize;
end AxiomOS.HAL.Context;
