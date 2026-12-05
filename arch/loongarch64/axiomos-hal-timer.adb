with AxiomOS.HAL.Counter;
package body AxiomOS.HAL.Timer is
   use type U64;
   Quantum : U64;
   procedure Program (Ticks : U64)
     with Import, Convention => C, External_Name => "axiom_program_timer";

   procedure Initialize (Info : Boot.Protocol.Boot_Info; Result : out Status; Bootstrap : Boolean := True) is
   begin
      Stop;
      if Bootstrap then Quantum := Counter.Frequency (Info) / 800 * 4; end if;
      Result := (if Quantum = 0 then Unsupported else Success);
   end Initialize;

   procedure Arm is
   begin
      Program (Quantum);
   end Arm;

   procedure Stop is
   begin
      Program (0);
   end Stop;

   procedure Acknowledge is
   begin
      Stop;
   end Acknowledge;

end AxiomOS.HAL.Timer;
