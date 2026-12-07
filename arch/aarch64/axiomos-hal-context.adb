with AxiomOS.Raw;
package body AxiomOS.HAL.Context is
   use type U64;
   function Decode_Data_Fault (Cause : U64) return Data_Fault is
     (if (Cause / 2 ** 26) mod 64 /= 16#24# or else (Cause and 16#3C#) /= 4 then Other_Fault
      elsif (Cause and 16#40#) /= 0 then Write_Miss else Read_Miss);
   function Setup (Local : U64) return U64
     with Import, Convention => C, External_Name => "axiom_context_setup";
   procedure Bind_Local (Local : U64)
     with Import, Convention => C, External_Name => "axiom_context_bind";
   procedure Rebind (Kernel_Stack, CPU : U64; Local : aliased in out Local_State) is
   begin
      Local.Logical_CPU := CPU;
      Local.Trap_Stack := Kernel_Stack;
      Bind_Local (Raw.Number (Local'Address));
   end Rebind;
   procedure Initialize (Kernel_Stack, CPU : U64; Local : aliased in out Local_State; Result : out Status) is
   begin
      Local.Trap_Stack := Kernel_Stack;
      Local.Logical_CPU := CPU;
      if Setup (Raw.Number (Local'Address)) = 1 then Result := Success;
      else Result := Unsupported; end if;
   end Initialize;
end AxiomOS.HAL.Context;
