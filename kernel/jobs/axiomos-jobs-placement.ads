with AxiomOS.SMP;
package AxiomOS.Jobs.Placement with Preelaborate is
   No_Target : constant := SMP.Max_CPUs;
   subtype Target is Natural range 0 .. No_Target;
   type Summary is record
      Online : Boolean := False;
      Load : Natural := 0;
      Free_Pages : Natural := 0;
      Locality_Rank : Natural := 0;
   end record;
   type Directory is array (SMP.CPU_Index range <>) of Summary;
   type Attempts is array (SMP.CPU_Index range <>) of Boolean;

   function Choose (Peers : Directory; Tried : Attempts) return Target;
end AxiomOS.Jobs.Placement;
