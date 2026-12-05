with AxiomOS.HAL.Console;
with AxiomOS.HAL.Counter;
with AxiomOS.HAL.CPU;
package body AxiomOS.HAL.Timer is
   use type U64;
   Quantum : U64;
   function Set_Deadline (Deadline : U64) return U64
     with Import, Convention => C, External_Name => "axiom_set_timer";
   procedure Set_Mask (Enabled : U64)
     with Import, Convention => C, External_Name => "axiom_mask_timer";

   procedure Initialize (Info : Boot.Protocol.Boot_Info; Result : out Status; Bootstrap : Boolean := True) is
   begin
      Stop;
      if Bootstrap then Quantum := Counter.Frequency (Info) / 200; end if;
      Result := Unsupported;
      if Quantum = 0 or else Set_Deadline (U64'Last) /= 0 then return; end if;
      Result := Success;
   end Initialize;

   procedure Arm is
   begin
      if Set_Deadline (CPU.Ticks + Quantum) /= 0 then Console.Panic ("SBI set_timer"); end if;
      Set_Mask (1);
   end Arm;

   procedure Stop is
   begin
      Set_Mask (0);
   end Stop;

   procedure Acknowledge is
   begin
      Stop;
   end Acknowledge;
end AxiomOS.HAL.Timer;
