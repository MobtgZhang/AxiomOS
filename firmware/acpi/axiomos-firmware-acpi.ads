with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Firmware.ACPI is
   type Affinity_ID is (No_Affinity_ID, Local_APIC_ID, X2APIC_ID, GICC_UID, RINTC_UID);
   Unknown_Locality : constant U64 := U64'Last;
   type CPU_Description is record
      Hardware_Id : U64 := 0;
      Enabled : Boolean := False;
      Affinity : Affinity_ID := No_Affinity_ID;
      Identifier : U32 := 0;
      Locality : U64 := Unknown_Locality;
   end record;
   type CPU_Array is array (Natural range 0 .. 63) of CPU_Description;
   type Topology is record
      CPUs : CPU_Array;
      Count : Natural := 0;
      Local_APIC : U64 := 16#FEE0_0000#;
   end record;
end AxiomOS.Firmware.ACPI;
