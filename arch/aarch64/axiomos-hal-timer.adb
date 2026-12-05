with AxiomOS.HAL.Counter;
with AxiomOS.HAL.CPU;
with AxiomOS.Raw;
package body AxiomOS.HAL.Timer is
   use type U32, U64;
   Distributor : constant U64 := 16#0800_0000#;
   Interface_Base : constant U64 := 16#0801_0000#;
   Virtual_Timer : constant := 27;
   Quantum : U64;
   procedure Program (Ticks : U64)
     with Import, Convention => C, External_Name => "axiom_program_timer";

   procedure Initialize (Info : Boot.Protocol.Boot_Info; Result : out Status; Bootstrap : Boolean := True) is
   begin
      Result := Unsupported;
      if (Raw.Load32 (Distributor + 16#FE8#) and 16#F0#) /= 16#20# then return; end if;
      if Bootstrap then Quantum := Counter.Frequency (Info) / 200; end if;
      if Quantum = 0 or else Quantum >= 2 ** 31 then return; end if;
      Stop;
      Raw.Store32 (Distributor + 16#180#, U32'Last);
      Raw.Store32 (Distributor + 16#280#, U32'Last);
      Raw.Store8 (Distributor + 16#400# + Virtual_Timer, 16#80#);
      Raw.Store32 (Distributor + 16#100#, 2 ** Virtual_Timer);
      if Bootstrap then Raw.Store32 (Distributor, 1); end if;
      Raw.Store32 (Interface_Base + 4, 16#FF#);
      Raw.Store32 (Interface_Base, 1);
      CPU.Fence;
      Result := Success;
   end Initialize;

   procedure Arm is
   begin
      Program (Quantum);
   end Arm;

   procedure Stop is
   begin
      Program (0);
   end Stop;

   procedure Acknowledge is null;
end AxiomOS.HAL.Timer;
