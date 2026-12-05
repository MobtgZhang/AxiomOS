with AxiomOS.HAL.Clock;
with AxiomOS.Raw;
package body AxiomOS.HAL.Timer is
   use type U32, U64;
   type U64_Array is array (Positive range <>) of U64;
   APIC : constant U64 := 16#FEE0_0000#;
   Quantum : U32;
   function APIC_Base return U64
     with Import, Convention => C, External_Name => "axiom_apic_base";
   procedure Mask_PIC
     with Import, Convention => C, External_Name => "axiom_mask_pic";

   procedure Initialize (Info : Boot.Protocol.Boot_Info; Result : out Status; Bootstrap : Boolean := True) is
      pragma Unreferenced (Info);
      Count : U32;
   begin
      Result := Unsupported;
      if (APIC_Base and 16#000F_FFFF_FFFF_FC00#) /= APIC + 16#800# then return; end if;
      if Bootstrap then Mask_PIC; end if;
      Raw.Store32 (APIC + 16#80#, 0);
      Raw.Store32 (APIC + 16#F0#, 16#1FF#);
      for Offset of U64_Array'(16#320#, 16#330#, 16#340#, 16#350#, 16#360#, 16#370#) loop
         Raw.Store32 (APIC + Offset, 16#1_0040#);
      end loop;
      Raw.Store32 (APIC + 16#3E0#, 3);
      if not Bootstrap then Stop; Result := Success; return; end if;
      Raw.Store32 (APIC + 16#380#, U32'Last);
      Clock.Delay_US (5_000);
      Count := Raw.Load32 (APIC + 16#390#);
      Stop;
      if Count = 0 or else Count = U32'Last then return; end if;
      Quantum := U32'Last - Count;
      Result := Success;
   end Initialize;

   procedure Arm is
   begin
      Raw.Store32 (APIC + 16#320#, 16#40#);
      Raw.Store32 (APIC + 16#380#, Quantum);
   end Arm;

   procedure Stop is
   begin
      Raw.Store32 (APIC + 16#320#, 16#1_0040#);
      Raw.Store32 (APIC + 16#380#, 0);
   end Stop;

   procedure Acknowledge is
   begin
      Stop;
      Raw.Store32 (APIC + 16#B0#, 0);
   end Acknowledge;
end AxiomOS.HAL.Timer;
